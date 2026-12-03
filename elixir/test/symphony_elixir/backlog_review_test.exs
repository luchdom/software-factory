defmodule SymphonyElixir.BacklogReviewTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{BacklogReview, OperatorBoard, OperatorState, OperatorVerification, PathSafety}

  @review_server Path.expand("../fixtures/backlog_review_server.py", __DIR__)

  defmodule FakeClient do
    def fetch_issues_by_states(states) do
      {:ok, Enum.filter(Application.get_env(:symphony_elixir, :backlog_test_issues, []), &(&1.state in states))}
    end

    def fetch_issues_by_ids(ids) do
      {:ok, Enum.filter(Application.get_env(:symphony_elixir, :backlog_test_issues, []), &(&1.id in ids))}
    end
  end

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-backlog-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    write_workflow_file!(Workflow.workflow_file_path(),
      workspace_root: root,
      poll_interval_ms: 600_000,
      tracker_endpoint: "http://127.0.0.1:1/graphql"
    )

    path = Workflow.workflow_file_path()

    File.write!(
      path,
      String.replace(
        File.read!(path),
        "agent:\n",
        "agent:\n  backlog_review_enabled: true\n  backlog_review_cooldown_ms: 60000\n"
      )
    )

    WorkflowStore.force_reload()
    old_client = Application.get_env(:symphony_elixir, :linear_client_module)
    Application.put_env(:symphony_elixir, :linear_client_module, FakeClient)
    Application.put_env(:symphony_elixir, :backlog_test_issues, [])

    on_exit(fn ->
      if old_client,
        do: Application.put_env(:symphony_elixir, :linear_client_module, old_client),
        else: Application.delete_env(:symphony_elixir, :linear_client_module)

      Application.delete_env(:symphony_elixir, :backlog_test_issues)
      File.rm_rf!(root)
    end)

    %{root: root, operator: OperatorState.default()}
  end

  test "native promotion ranks eligible Backlog in code and checks a new higher-priority issue before writing", %{operator: operator} do
    original = :sys.get_state(WorkflowStore)
    on_exit(fn -> :sys.replace_state(WorkflowStore, fn _ -> original end) end)
    profile = %{"coordinator_enabled" => true, "intake_owner" => "symphony"}
    :sys.replace_state(WorkflowStore, fn state -> %{state | settings: %{state.settings | project: profile}} end)
    first = raw_issue() |> Map.merge(%{"priority" => 2, "createdAt" => "2026-01-01T00:00:00Z"})
    later = Map.merge(first, %{"id" => "other", "identifier" => "ENG-2", "priority" => 3})
    incomplete = first |> Map.put("id", "incomplete") |> put_in(["inverseRelations", "pageInfo", "hasNextPage"], true)
    assert BacklogReview.no_ready_or_active_work?([put_in(incomplete, ["state", "name"], "Todo")], operator)

    pages = fn document, %{"after" => cursor} ->
      assert document =~ ~s("backlog", "started")
      n = String.to_integer(cursor || "0")

      if n < 10,
        do: page(List.duplicate(first, 50), %{"hasNextPage" => true, "endCursor" => Integer.to_string(n + 1)}),
        else: page([later], %{"hasNextPage" => false})
    end

    assert {:ok, rows} = BacklogReview.fetch_project(pages)
    assert length(rows) == 501 and List.last(rows) == later
    model = fn _ -> flunk("native selection started a model") end
    opts = [query: query([later, incomplete, first]), reviewer: model]
    assert {:ok, %{selection: :rules} = nomination} = BacklogReview.run(operator, opts)
    assert nomination.issue_id == first["id"]
    changed = query([first, %{later | "priority" => 1}])
    assert {:error, :nomination_no_longer_ready} = BacklogReview.promote(nomination, operator, query: changed)

    promote = fn
      "query" <> _, _ ->
        nodes = if Process.get(:promoted), do: [put_in(first, ["state", "name"], "Todo")], else: [first, later]
        page(nodes, %{"hasNextPage" => false})

      "mutation SymphonyBacklogPromote" <> _, %{"id" => id} ->
        assert id == first["id"]
        Process.put(:promoted, true)
        {:ok, %{"data" => %{"issueUpdate" => %{"success" => true}}}}

      "mutation SymphonyBacklogDecision" <> _, %{"body" => body} ->
        assert body =~ "Highest-priority"
        {:ok, %{"data" => %{"commentCreate" => %{"success" => true}}}}
    end

    assert {:ok, _} = BacklogReview.promote(nomination, operator, query: promote)
  end

  test "the product switch is checked again after reading Linear and before the Todo write", %{root: root, operator: operator} do
    {:ok, root} = PathSafety.canonicalize(root)
    original = :sys.get_state(WorkflowStore)
    on_exit(fn -> :sys.replace_state(WorkflowStore, fn _ -> original end) end)

    project = %{
      "coordinator_enabled" => true,
      "intake_owner" => "symphony",
      "repository" => root,
      "repository_key" => "sample",
      "linear_project" => "project",
      "intake_settings" => ".ai/workflow.json"
    }

    config = %{original.settings | project: project}
    :sys.replace_state(WorkflowStore, fn state -> %{state | settings: config} end)
    path = Path.join(root, project["intake_settings"])
    File.mkdir_p!(Path.dirname(path))
    settings = %{"schemaVersion" => 1, "repositoryKey" => "sample", "linear" => %{"projectSlug" => "project"}, "symphony" => %{"promoteBacklog" => true}}
    write = fn data -> File.write!(path, Jason.encode!(data)) end
    write.(settings)
    assert BacklogReview.promotion_setting(config) == :enabled
    item = raw_issue()
    assert {:ok, nomination} = BacklogReview.run(operator, query: query([item]))

    disable_on_read = fn document, args ->
      write.(put_in(settings["symphony"]["promoteBacklog"], false))
      query([item]).(document, args)
    end

    assert {:error, :nomination_no_longer_ready} = BacklogReview.promote(nomination, operator, query: disable_on_read)
    assert BacklogReview.promotion_setting(config) == :disabled

    for invalid <- [put_in(settings["linear"]["projectSlug"], "other"), put_in(settings["symphony"]["promoteBacklog"], "true"), %{settings | "repositoryKey" => "other"}] do
      write.(invalid)
      assert BacklogReview.promotion_setting(config) == :invalid_settings
    end

    duplicate = String.replace(Jason.encode!(settings), ~s("promoteBacklog":true), ~s("promoteBacklog":false,"promoteBacklog":true))
    File.write!(path, duplicate)
    assert BacklogReview.promotion_setting(config) == :invalid_settings
    File.rm!(path)
    assert BacklogReview.promotion_setting(config) == :invalid_settings
    File.write!(path <> ".other", Jason.encode!(settings))
    File.ln_s!(path <> ".other", path)
    assert BacklogReview.promotion_setting(config) == :invalid_settings
  end

  test "one review owns the slot, pause then resume invalidates its result and permits a fresh review", %{root: root} do
    owner = self()
    name = __MODULE__.Lifecycle

    review = fn _ ->
      send(owner, {:review_started, self()})

      receive do
        {:result, result} -> result
      end
    end

    promote = fn _, _ ->
      send(owner, :unexpected_promotion)
      {:ok, "DEMO-1"}
    end

    pid =
      start_supervised!(
        {Orchestrator, name: name, backlog_review_fun: review, backlog_promote_fun: promote, backlog_review_path: Path.join(root, "review.json"), operator_state_path: Path.join(root, "operator.json")}
      )

    assert_receive {:review_started, worker}, 1_000
    send(pid, :run_poll_cycle)
    assert Orchestrator.snapshot(name, 1_000).queue_review.status == "reviewing"
    refute_receive {:review_started, _}, 50
    assert {:ok, _} = Orchestrator.operator_control(name, :pause)
    assert {:ok, _} = Orchestrator.operator_control(name, :continue_intake)
    send(worker, {:result, {:ok, %{decision: "nominate", identifier: "DEMO-1", digest: "old-review"}}})
    assert_status(name, "discarded")
    refute_receive :unexpected_promotion
    assert :sys.get_state(pid).queue_review.digest == nil
    :sys.replace_state(pid, &%{&1 | queue_review: %{&1.queue_review | next_review_at: "2000-01-01T00:00:00Z"}})
    send(pid, :run_poll_cycle)
    assert_receive {:review_started, next_worker}, 1_000
    send(next_worker, {:result, {:ok, %{decision: "none", reason: "No ready work", digest: "reviewed"}}})
    assert_status(name, "no_match")
    assert :sys.get_state(pid).queue_review.digest == "reviewed"
    stop_supervised!(Orchestrator)

    start_supervised!({Orchestrator, name: name, backlog_review_fun: review, backlog_review_path: Path.join(root, "review.json"), operator_state_path: Path.join(root, "operator.json")})

    assert Orchestrator.snapshot(name, 1_000).queue_review.status == "no_match"
    refute_receive {:review_started, _}, 50
  end

  test "a pending retry prevents backlog review", %{root: root} do
    owner = self()
    path = Path.join(root, "operator.json")
    :ok = OperatorState.save(path, %{OperatorState.default() | paused: true})
    name = __MODULE__.Retry

    pid =
      start_supervised!({Orchestrator, name: name, operator_state_path: path, backlog_review_path: Path.join(root, "review.json"), backlog_review_fun: fn _ -> send(owner, :review_started) end})

    :sys.replace_state(
      pid,
      &%{&1 | retry_attempts: %{"other" => %{attempt: 1, due_at_ms: System.monotonic_time(:millisecond) + 100_000}}}
    )

    assert {:ok, _} = Orchestrator.operator_control(name, :continue_intake)
    send(pid, :run_poll_cycle)
    assert Orchestrator.snapshot(name, 1_000).queue_review.status == "idle"
    refute_receive :review_started
  end

  test "blocked Todo permits review but eligible Todo and active ownership prevent it", %{operator: operator} do
    todo = put_in(raw_issue(), ["state"], %{"name" => "Todo", "type" => "unstarted"})
    blocked = put_in(todo, ["inverseRelations", "nodes"], [blocker("In Progress")])
    assert BacklogReview.no_ready_or_active_work?([blocked], operator)
    refute BacklogReview.no_ready_or_active_work?([todo], operator)
    active = put_in(todo, ["state", "name"], "In Progress")
    refute BacklogReview.no_ready_or_active_work?([active], operator)
  end

  test "review rejects failed health, unfinished formal dependencies, holds and pending owner decisions", %{
    operator: operator
  } do
    item = raw_issue()
    reviewer = fn _ -> flunk("unready work must not reach the model") end

    assert {:error, :queue_or_health_changed} =
             BacklogReview.run(operator, query: query([item]), health: fn -> false end, reviewer: reviewer)

    held = %{operator | holds: %{item["id"] => %{}}}

    assert {:ok, %{decision: "none"}} =
             BacklogReview.run(held, query: query([item]), health: fn -> true end, reviewer: reviewer)

    refute BacklogReview.eligible?(put_in(item, ["inverseRelations", "nodes"], [blocker("Todo")]), operator)

    pending =
      put_in(item, ["comments", "nodes"], [
        %{
          "updatedAt" => "2026-11-08",
          "body" => "## Symphony Workpad\n### Current checkpoint: owner registration-policy decision required\n"
        }
      ])

    refute BacklogReview.eligible?(pending, operator)

    resolved =
      put_in(pending, ["comments", "nodes"], [
        %{
          "updatedAt" => "2026-11-09",
          "body" => "## Symphony Workpad\n- Decision status: resolved\n### Historical owner question\n"
        }
      ])

    assert BacklogReview.eligible?(resolved, operator)
    refute BacklogReview.eligible?(put_in(item, ["labels", "nodes"], [%{"name" => "needs-human"}]), operator)
  end

  test "promotion checks fresh scope, full revision, dependencies and eligible Todo before mutating", %{
    operator: operator
  } do
    item = raw_issue()
    {:ok, nomination} = BacklogReview.validate_decision(decision(item), [item])
    nomination = Map.put(nomination, :scope, BacklogReview.scope())

    for changed <- [
          put_in(item, ["updatedAt"], "new"),
          put_in(item, ["inverseRelations", "nodes"], [blocker("Todo")]),
          put_in(item, ["project", "slugId"], "different")
        ] do
      assert {:error, :nomination_no_longer_ready} =
               BacklogReview.promote(nomination, operator, query: query([changed]))
    end

    ready = raw_issue("two") |> put_in(["state"], %{"name" => "Todo", "type" => "unstarted"})

    assert {:error, :nomination_no_longer_ready} =
             BacklogReview.promote(nomination, operator, query: query([item, ready]))

    assert {:error, :nomination_no_longer_ready} =
             BacklogReview.promote(nomination, %{operator | paused: true}, query: fn _, _ -> flunk("paused write") end)

    assert {:error, :nomination_no_longer_ready} =
             BacklogReview.promote(nomination, %{operator | holds: %{"one" => %{}}}, query: query([item]))
  end

  test "success changes only state, confirms Todo and records PM Staff decision", %{operator: operator} do
    item = raw_issue()
    {:ok, nomination} = BacklogReview.validate_decision(decision(item), [item])
    nomination = Map.put(nomination, :scope, BacklogReview.scope())
    {:ok, calls} = Agent.start_link(fn -> [] end)

    query = fn text, variables ->
      Agent.update(calls, &[{text, variables} | &1])

      cond do
        String.contains?(text, "mutation SymphonyBacklogPromote") ->
          {:ok, %{"data" => %{"issueUpdate" => %{"success" => true}}}}

        String.contains?(text, "mutation SymphonyBacklogDecision") ->
          {:ok, %{"data" => %{"commentCreate" => %{"success" => true}}}}

        true ->
          promoted =
            Enum.any?(Agent.get(calls, & &1), fn {q, _} -> String.contains?(q, "mutation SymphonyBacklogPromote") end)

          query([if(promoted, do: put_in(item, ["state", "name"], "Todo"), else: item)]).(text, variables)
      end
    end

    assert {:ok, "DEMO-one"} = BacklogReview.promote(nomination, operator, query: query)
    writes = Agent.get(calls, & &1) |> Enum.filter(fn {q, _} -> String.starts_with?(q, "mutation") end)
    assert length(writes) == 2

    assert Enum.any?(writes, fn {q, v} ->
             String.contains?(q, "input: {stateId: $state}") and v == %{"id" => "one", "state" => "todo-state"}
           end)

    assert Enum.any?(writes, fn {_, v} -> (v["body"] || "") =~ "PM: Ready within scope" end)
    Agent.stop(calls)
  end

  test "host-blocked backlog requires a current source-bound receipt at nomination and promotion", context do
    item = host_blocked_issue()
    workspace = Path.join(context.root, item["identifier"])
    File.mkdir_p!(workspace)
    {_, 0} = System.cmd("git", ["init", "-q", workspace])
    {_, 0} = System.cmd("git", ["-C", workspace, "-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "--allow-empty", "-qm", "fixture"])
    File.write!(Path.join(workspace, "source.txt"), "original")
    receipt_path = Path.join([context.root, ".symphony", "verifications", item["identifier"] <> ".json"])
    {:ok, fingerprint} = OperatorVerification.fingerprint(workspace)

    for status <- [nil, "failed", "stale"] do
      if status, do: save_host_receipt(receipt_path, status, fingerprint)
      refute BacklogReview.eligible?(item, context.operator)
      opts = [query: query([item]), health: fn -> true end, reviewer: fn _ -> flunk("Host-blocked candidate reached review") end]
      assert {:ok, %{decision: "none"}} = BacklogReview.run(context.operator, opts)
    end

    save_host_receipt(receipt_path, "passed", fingerprint)
    assert BacklogReview.eligible?(item, context.operator)
    assert BacklogReview.eligible?(raw_issue("independent"), context.operator)
    opts = [query: query([item]), health: fn -> true end, reviewer: fn _ -> {:ok, decision(item)} end]
    assert {:ok, %{decision: "nominate"} = nomination} = BacklogReview.run(context.operator, opts)
    File.write!(Path.join(workspace, "source.txt"), "changed after nomination")
    assert %{"status" => "stale"} = OperatorVerification.receipt(item["identifier"])
    refute BacklogReview.eligible?(item, context.operator)
    stale_result = BacklogReview.promote(nomination, context.operator, query: query([item]))
    assert {:error, :nomination_no_longer_ready} = stale_result
    {:ok, current} = OperatorVerification.fingerprint(workspace)
    save_host_receipt(receipt_path, "passed", current)
    calls = start_supervised!({Agent, fn -> [] end})
    assert {:ok, "DEMO-one"} = BacklogReview.promote(nomination, context.operator, query: successful_promotion(item, calls))
  end

  defp host_blocked_issue do
    body = "## Symphony Workpad\nDecision status: resolved\nStage: Answer recorded\n\n### Durable capability blocker\nChromium failed: MachPortRendezvousServer\n"
    put_in(raw_issue(), ["comments", "nodes"], [%{"body" => body, "updatedAt" => "2026-11-08T18:00:00Z"}])
  end

  defp save_host_receipt(path, status, fingerprint) do
    assert :ok = OperatorState.save(path, %{"status" => status, "source_sha256" => fingerprint, "output" => "fixture"})
  end

  defp successful_promotion(item, calls) do
    fn text, variables ->
      Agent.update(calls, &[text | &1])

      cond do
        String.contains?(text, "mutation SymphonyBacklogPromote") ->
          {:ok, %{"data" => %{"issueUpdate" => %{"success" => true}}}}

        String.contains?(text, "mutation SymphonyBacklogDecision") ->
          {:ok, %{"data" => %{"commentCreate" => %{"success" => true}}}}

        true ->
          promoted = Enum.any?(Agent.get(calls, & &1), &String.contains?(&1, "mutation SymphonyBacklogPromote"))
          query([if(promoted, do: put_in(item, ["state", "name"], "Todo"), else: item)]).(text, variables)
      end
    end
  end

  test "interrupted checkpoint and malformed state fail safely across restart", %{root: root} do
    path = Path.join(root, ".symphony/review.json")
    review = %{BacklogReview.initial() | status: "reviewing", next_review_at: "2999-01-01T00:00:00Z"}
    assert :ok = BacklogReview.save(path, review)
    assert %{status: "interrupted"} = BacklogReview.load(path)
    refute BacklogReview.due?(BacklogReview.load(path))
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    File.write!(path, "invalid")
    assert %{status: "error"} = bad = BacklogReview.load(path)
    refute BacklogReview.due?(bad)
  end

  test "a repeated unchanged no-match skips another model call", %{operator: operator} do
    items = [raw_issue()]
    reviewer = fn _ -> {:ok, %{"decision" => "none", "reason" => "Wait for agreed scope"}} end
    opts = [query: query(items), health: fn -> true end, reviewer: reviewer]
    assert {:ok, %{digest: digest}} = BacklogReview.run(operator, opts)
    operator = Map.put(operator, :queue_review_digest, digest)

    assert {:ok, %{reason: "The backlog is unchanged" <> _}} =
             BacklogReview.run(operator, Keyword.put(opts, :reviewer, fn _ -> flunk("repeat review") end))
  end

  test "failed replacement preserves the previous contents and removes the temporary checkpoint", %{root: root} do
    destination = Path.join(root, "state/review.json")
    File.mkdir_p!(destination)
    marker = Path.join(destination, "existing")
    File.write!(marker, "preserve")

    assert {:error, _} = BacklogReview.save(destination, BacklogReview.initial())
    assert File.read!(marker) == "preserve"
    assert File.ls!(Path.dirname(destination)) == ["review.json"]
    refute BacklogReview.due?(%{BacklogReview.initial() | next_review_at: "invalid"})
  end

  test "pagination returns the ordered project snapshot and refuses repeated or missing cursors" do
    first = raw_issue("first")
    second = raw_issue("second")

    query = fn _query, %{"project" => "project", "after" => cursor} ->
      case cursor do
        nil -> page([first], %{"hasNextPage" => true, "endCursor" => "next"})
        "next" -> page([second], %{"hasNextPage" => false})
      end
    end

    assert {:ok, [^first, ^second]} = BacklogReview.fetch_project(query)

    for info <- [%{"hasNextPage" => true, "endCursor" => "repeated"}, %{"hasNextPage" => true}, %{}] do
      assert {:error, :project_snapshot_incomplete} = BacklogReview.fetch_project(fn _, _ -> page([first], info) end)
    end
  end

  test "partial snapshots and invalid reviewer output cannot nominate an issue", %{operator: operator} do
    item = raw_issue()
    snapshot = [query: query([item]), health: fn -> true end]

    assert {:error, :project_snapshot_unavailable} =
             BacklogReview.run(operator, query: fn _, _ -> {:error, :timeout} end, health: fn -> true end)

    assert {:error, :invalid_review_result} = BacklogReview.run(operator, snapshot ++ [reviewer: fn _ -> :invalid end])
    assert {:error, :invalid_nomination} = BacklogReview.run(operator, snapshot ++ [reviewer: fn _ -> {:ok, %{}} end])
    refute BacklogReview.eligible?(put_in(item, ["state", "type"], "completed"), operator)
    assert {:error, :nomination_no_longer_ready} = BacklogReview.promote(%{}, %{operator | paused: true})
  end

  test "default board health requires a recent completed refresh with a valid timestamp", %{operator: operator} do
    assert {:error, :queue_or_health_changed} = BacklogReview.run(operator)
    :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe()
    board = start_supervised!({OperatorBoard, fetch: fn -> {:ok, []} end, interval: 600_000})
    await_board_refresh()
    assert {:ok, %{decision: "none"}} = BacklogReview.run(operator, query: query([]))

    for invalid <- ["2000-01-01T00:00:00Z", "2999-01-01T00:00:00Z", "unknown"] do
      :sys.replace_state(board, &%{&1 | updated_at: invalid})
      assert {:error, :queue_or_health_changed} = BacklogReview.run(operator)
    end
  end

  test "the queue reviewer uses the result tool and verifies completed specialist identities", %{root: root, operator: operator} do
    trace = configure_review_server(root, "staff-engineer")
    owner = self()
    observer = fn event -> send(owner, {:queue_event, event.event}) end

    assert {:ok, %{decision: "nominate", issue_id: "one", pm_review: "Fits the milestone.", staff_review: "Ready to build."}} =
             BacklogReview.run(Map.put(operator, :review_recipient, owner), query: query([raw_issue()]), health: fn -> true end, on_message: observer)

    assert_received {:backlog_review_port, ^owner, port}
    assert Port.info(port) == nil
    assert_received {:queue_event, :tool_call_failed}
    assert_received {:queue_event, :tool_call_completed}
    requests = read_review_trace(trace)
    assert MapSet.new(for %{"method" => "thread/read", "params" => %{"threadId" => id}} <- requests, do: id) == MapSet.new(["pm", "staff"])
    assert %{"dynamicTools" => [%{"name" => "queue_review_result"}], "sandbox" => "read-only"} = request_params(requests, "thread/start")
    assert %{"input" => [%{"text" => prompt}]} = request_params(requests, "turn/start")
    assert prompt =~ "queue coordinator for Workflow guide"
    assert prompt =~ Path.join(Path.dirname(Workflow.workflow_file_path()), "docs/WORKFLOW.md")

    assert Enum.any?(requests, &match?(%{"id" => 100, "result" => %{"success" => false}}, &1))
    assert Enum.any?(requests, &match?(%{"id" => 101, "result" => %{"success" => true}}, &1))
  end

  test "the profile review uses its repository guidance and rejects a substitute specialist", %{root: root, operator: operator} do
    {:ok, root} = PathSafety.canonicalize(root)
    repo = Path.join(root, "inventory")
    trace = configure_review_server(root, "developer")
    original = :sys.get_state(WorkflowStore)
    on_exit(fn -> :sys.replace_state(WorkflowStore, fn _ -> original end) end)
    profile = %{"name" => "Inventory", "repository" => repo, "state_root" => root, "guidance" => ["AGENTS.md", "docs/DELIVERY.md"]}
    :sys.replace_state(WorkflowStore, fn state -> %{state | settings: %{state.settings | project: profile}} end)

    assert {:error, :review_did_not_return_a_decision} =
             BacklogReview.run(operator, query: query([raw_issue()]), health: fn -> true end)

    assert %{"input" => [%{"text" => prompt}], "sandboxPolicy" => %{"type" => "readOnly"}} =
             request_params(read_review_trace(trace), "turn/start")

    assert prompt =~ "queue coordinator for Inventory"
    assert prompt =~ "#{repo}/AGENTS.md\n#{repo}/docs/DELIVERY.md"
    refute prompt =~ "queue coordinator for Workflow guide"
  end

  test "a symlink cannot redirect the queue review workspace", %{root: root, operator: operator} do
    external = Path.join(root, "other-workspace")
    File.mkdir!(external)
    File.mkdir!(Path.join(root, ".symphony"))
    File.ln_s!(external, Path.join(root, ".symphony/queue-review"))
    assert {:error, :unsafe_review_workspace} = BacklogReview.run(operator, query: query([raw_issue()]), health: fn -> true end)
    assert File.ls!(external) == []
  end

  test "specialist evidence requires both real roles and completed children of this review" do
    evidence = %{roles: %{}, completed: MapSet.new()}
    root = "root"

    for source <- ["cli", %{"subAgent" => "review"}, nil] do
      assert BacklogReview.observe_specialists(
               evidence,
               %{payload: %{"method" => "thread/started", "params" => %{"thread" => %{"source" => source}}}},
               root
             ) == evidence
    end

    evidence =
      Enum.reduce([{"pm", "product-manager"}, {"staff", "staff-engineer"}], evidence, fn {id, role}, e ->
        BacklogReview.observe_specialists(
          e,
          %{
            payload: %{
              "method" => "thread/started",
              "params" => %{"thread" => %{"id" => id, "agentRole" => role, "parentThreadId" => root}}
            }
          },
          root
        )
      end)

    refute BacklogReview.specialists_completed?(evidence)

    completed = %{
      payload: %{
        "method" => "item/completed",
        "params" => %{
          "threadId" => root,
          "item" => %{
            "type" => "collabAgentToolCall",
            "agentsStates" => %{"pm" => %{"status" => "completed"}, "staff" => %{"status" => "completed"}}
          }
        }
      }
    }

    assert BacklogReview.specialists_completed?(BacklogReview.observe_specialists(evidence, completed, root))
    activity = fn id -> %{payload: %{"method" => "item/completed", "params" => %{"threadId" => root, "item" => %{"type" => "subAgentActivity", "kind" => "completed", "agentThreadId" => id}}}} end
    protocol_evidence = evidence |> BacklogReview.observe_specialists(activity.("pm"), root)
    refute BacklogReview.specialists_completed?(protocol_evidence)
    verified = BacklogReview.observe_specialists(protocol_evidence, activity.("staff"), root)
    assert BacklogReview.specialists_completed?(verified)
  end

  test "read-only review session disables each MCP and plugin and rejects a remaining external tool", %{root: root} do
    workspace = Path.join(root, "review")
    File.mkdir_p!(workspace)
    trace = Path.join(root, "protocol.jsonl")
    script = Path.join(root, "fake_codex.py")

    File.write!(script, """
    import sys,json
    for line in sys.stdin:
      msg=json.loads(line)
      with open(#{inspect(trace)},'a') as out: out.write(json.dumps(msg)+'\\n')
      method=msg.get('method'); result=None
      if method=='initialize': result={}
      elif method=='config/read': result={'config':{'mcp_servers':{'github':{'enabled':True},'pos_styleguide':{'enabled':True}},'plugins':{'external@plugin':{'enabled':True}}}}
      elif method=='thread/start': result={'thread':{'id':'review-thread'}}
      elif method=='mcpServerStatus/list': result={'data':[],'nextCursor':None}
      elif method=='turn/start':
        print(json.dumps({'id':msg['id'],'result':{'turn':{'id':'review-turn'}}}),flush=True)
        for method in ['turn/completed','turn/failed','turn/cancelled','turn/input_required']:
          print(json.dumps({'method':method,'params':{'threadId':'child-thread'}}),flush=True)
        print(json.dumps({'method':'turn/completed','params':{'threadId':'review-thread','turn':{'id':'old-turn'}}}),flush=True)
        print(json.dumps({'method':'turn/updated','params':{'threadId':'review-thread','turnId':'old-turn','requiresInput':True}}),flush=True)
        print(json.dumps({'method':'item/completed','params':{'threadId':'review-thread','item':{'type':'agentMessage','text':'parent finished'}}}),flush=True)
        print(json.dumps({'method':'turn/completed','params':{'threadId':'review-thread'}}),flush=True)
        continue
      if result is not None: print(json.dumps({'id':msg['id'],'result':result}),flush=True)
    """)

    write_workflow_file!(Workflow.workflow_file_path(),
      workspace_root: root,
      codex_command: "python3 #{script}",
      codex_approval_policy: "never",
      codex_thread_sandbox: "danger-full-access",
      codex_turn_sandbox_policy: %{type: "dangerFullAccess"}
    )

    assert {:ok, session} = AppServer.start_session(workspace, read_only: true, tool_specs: [])
    refute session.auto_approve_requests
    assert session.thread_sandbox == "read-only"

    owner = self()
    issue = %Issue{id: "review", identifier: "REVIEW", title: "review"}

    assert {:ok, _} =
             AppServer.run_turn(session, "read only", issue, on_message: &send(owner, {:observed_event, &1}))

    assert_receive {:observed_event, %{event: :notification, payload: %{"method" => "item/completed"}}}

    AppServer.stop_session(session)
    requests = File.read!(trace) |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    thread = Enum.find(requests, &(&1["method"] == "thread/start"))["params"]
    assert thread["dynamicTools"] == []
    assert get_in(thread, ["config", "mcp_servers", "github", "enabled"]) == false
    assert get_in(thread, ["config", "mcp_servers", "pos_styleguide", "enabled"]) == false
    assert get_in(thread, ["config", "plugins", "external@plugin", "enabled"]) == false
    assert get_in(thread, ["config", "features", "apps"]) == false
    turn = Enum.find(requests, &(&1["method"] == "turn/start"))["params"]
    assert turn["sandboxPolicy"] == %{"type" => "readOnly"}

    original = File.read!(script)

    for {status, event} <- [{"failed", :turn_failed}, {"interrupted", :turn_cancelled}] do
      ending = "'threadId':'review-thread','turn':{'id':'review-turn','status':'#{status}','items':['private']}}}),flush=True)"
      changed = String.replace(original, "'threadId':'review-thread'}}),flush=True)", ending)
      File.write!(script, changed)
      assert {:error, {^event, diagnostics}} = AppServer.run(workspace, "test failed parent turn", issue, read_only: true, tool_specs: [])
      refute inspect(diagnostics) =~ "private"
    end

    File.write!(script, original)

    File.write!(
      script,
      String.replace(File.read!(script), "'data':[]", "'data':[{'name':'leaked','tools':{'mutate':{}}}]")
    )

    assert {:error, :review_external_tools_still_enabled} =
             AppServer.start_session(workspace, read_only: true, tool_specs: [])
  end

  test "crashed review records a durable cooldown without promotion", %{root: root} do
    name = __MODULE__.Crashed

    start_supervised!({Orchestrator, name: name, backlog_review_path: Path.join(root, "review.json"), backlog_review_fun: fn _ -> exit(:unexpected_failure) end})

    assert_status(name, "error")
    saved = BacklogReview.load(Path.join(root, "review.json"))
    refute BacklogReview.due?(saved)
    assert saved.digest == nil
  end

  test "timeout closes the owned app-server port and terminates its review worker", %{root: root} do
    owner = self()
    name = __MODULE__.TimedOut

    reviewer = fn operator ->
      port = Port.open({:spawn_executable, ~c"/bin/cat"}, [:binary])
      send(operator.review_recipient, {:backlog_review_port, self(), port})
      send(owner, {:port, port, self()})

      receive do
        :finish -> {:ok, %{decision: "none", reason: "done"}}
      end
    end

    pid =
      start_supervised!({Orchestrator, name: name, backlog_review_path: Path.join(root, "review.json"), backlog_review_fun: reviewer})

    assert_receive {:port, port, worker}, 1_000
    _ = Orchestrator.snapshot(name, 1_000)
    task = :sys.get_state(pid).queue_review_task.task
    send(pid, {:backlog_review_timeout, task.ref})
    assert_status(name, "error")
    assert :erlang.port_info(port) == :undefined
    refute Process.alive?(worker)
  end

  defp query(items) do
    fn text, _ ->
      assert String.starts_with?(text, "query SymphonyBacklogReview")
      page(items, %{"hasNextPage" => false})
    end
  end

  defp page(items, info), do: {:ok, %{"data" => %{"issues" => %{"nodes" => items, "pageInfo" => info}}}}

  defp await_board_refresh do
    if is_nil(OperatorBoard.snapshot().updated_at) do
      assert_receive :observability_updated, 1_000
      await_board_refresh()
    end
  end

  defp configure_review_server(root, staff_role) do
    trace = Path.join(root, "queue-trace.jsonl")

    write_workflow_file!(Workflow.workflow_file_path(),
      workspace_root: root,
      codex_command: ~s(python3 "#{@review_server}" "#{trace}" #{staff_role}),
      codex_read_timeout_ms: 2_000,
      codex_turn_timeout_ms: 5_000
    )

    trace
  end

  defp read_review_trace(path), do: path |> File.stream!() |> Enum.map(&Jason.decode!/1)
  defp request_params(requests, method), do: Enum.find(requests, &(&1["method"] == method))["params"]

  defp raw_issue(id \\ "one") do
    %{
      "id" => id,
      "identifier" => "DEMO-#{id}",
      "title" => "Build a useful page",
      "updatedAt" => "2026-11-08T18:00:00Z",
      "project" => %{"id" => "project-id", "slugId" => "project"},
      "state" => %{"name" => "Backlog", "type" => "backlog"},
      "team" => %{"states" => %{"nodes" => [%{"id" => "todo-state", "name" => "Todo"}]}},
      "labels" => %{"nodes" => []},
      "comments" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}},
      "inverseRelations" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}}
    }
  end

  defp blocker(state),
    do: %{"type" => "blocks", "issue" => %{"id" => "dep", "state" => %{"name" => state, "type" => "started"}}}

  defp decision(item),
    do: %{
      "decision" => "nominate",
      "issue_id" => item["id"],
      "reason" => "Independent work is ready",
      "pm_review" => "Ready within scope",
      "staff_review" => "No unresolved prerequisites"
    }

  defp assert_status(name, expected, attempts \\ 50)
  defp assert_status(name, expected, 0), do: assert(Orchestrator.snapshot(name, 1_000).queue_review.status == expected)

  defp assert_status(name, expected, attempts) do
    if Orchestrator.snapshot(name, 1_000).queue_review.status != expected do
      Process.sleep(10)
      assert_status(name, expected, attempts - 1)
    end
  end
end
