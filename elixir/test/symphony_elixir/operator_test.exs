defmodule SymphonyElixir.OperatorTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{OperatorBoard, OperatorState}

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-operator-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: root, tracker_kind: "memory")
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "private state survives restart and malformed state fails closed", %{root: root} do
    assert OperatorState.path() == nil
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: root, tracker_kind: "memory", server_port: 0)
    path = OperatorState.path()
    assert path == Path.join(root, ".symphony/operator-state.json")
    assert {:ok, defaults} = OperatorState.load(path)
    assert defaults == OperatorState.default()
    assert OperatorState.load(nil) == {:ok, defaults}
    assert OperatorState.save(nil, defaults) == :ok

    saved = %{defaults | paused: true, instructions: %{"issue" => "Keep the acceptance criteria."}}
    assert :ok = OperatorState.save(path, saved)
    assert {:ok, ^saved} = OperatorState.load(path)
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert Bitwise.band(File.stat!(Path.dirname(path)).mode, 0o777) == 0o700

    File.write!(path, "broken")
    assert {:error, :invalid_operator_state} = OperatorState.load(path)
    name = Module.concat(__MODULE__, :CorruptState)
    pid = start_supervised!({Orchestrator, name: name, operator_state_path: path})
    assert Orchestrator.snapshot(name, 1_000).operator.paused
    assert {:error, :invalid_operator_state} = Orchestrator.operator_control(name, :continue_intake)
    assert Process.alive?(pid)
  end

  test "pausing and instructions are durable without changing tracker issues", %{root: root} do
    path = Path.join(root, ".symphony/operator-state.json")
    name = Module.concat(__MODULE__, :PausedState)
    start_supervised!({Orchestrator, name: name, operator_state_path: path})
    assert {:ok, %{paused: true}} = Orchestrator.operator_control(name, :pause)

    assert {:ok, _} =
             Orchestrator.operator_control(name, :instruction, %{
               "id" => "one",
               "text" => "  Use the existing workspace.  "
             })

    assert {:ok, %{instructions: %{"one" => "Use the existing workspace."}}} = OperatorState.load(path)

    assert {:error, :invalid_instruction} =
             Orchestrator.operator_control(name, :instruction, %{"id" => "one", "text" => "  "})

    assert {:error, :invalid_instruction} =
             Orchestrator.operator_control(name, :instruction, %{"id" => "one", "text" => String.duplicate("a", 8_001)})

    assert {:error, :unsupported_operator_action} = Orchestrator.operator_control(name, :shell)
    send(name, :run_poll_cycle)
    assert %{running: [], operator: %{paused: true}} = Orchestrator.snapshot(name, 1_000)
    assert {:ok, %{paused: false}} = Orchestrator.operator_control(name, :continue_intake)
    assert {:error, :issue_not_running} = Orchestrator.operator_control(name, :stop, %{"identifier" => "MISSING", "started_at" => ""})
    assert {:error, :orchestrator_unavailable} = Orchestrator.operator_control(__MODULE__.Missing, :pause)
  end

  test "operator stop terminates the owned task, preserves files, and holds the issue across restart", %{root: root} do
    path = Path.join(root, ".symphony/operator-state.json")
    name = Module.concat(__MODULE__, :StoppedState)
    pid = start_supervised!({Orchestrator, name: name, operator_state_path: path})
    workspace = Path.join(root, "DEMO-177")
    File.mkdir_p!(workspace)
    File.write!(Path.join(workspace, "unfinished.txt"), "preserved")

    {:ok, worker} =
      Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fn ->
        receive do
          :finish -> :ok
        end
      end)

    monitor = Process.monitor(worker)
    issue = %Issue{id: "one", identifier: "DEMO-177", state: "In Progress"}
    started_at = DateTime.utc_now()

    entry = %{
      identifier: issue.identifier,
      issue: issue,
      pid: worker,
      ref: make_ref(),
      workspace_path: workspace,
      started_at: started_at
    }

    :sys.replace_state(pid, &%{&1 | running: %{"one" => entry}})

    assert {:error, :issue_not_running} =
             Orchestrator.operator_control(name, :stop, %{"identifier" => "DEMO-177", "started_at" => ""})

    assert {:ok, %{paused: true, holds: %{"one" => _}}} =
             Orchestrator.operator_control(name, :stop, %{"identifier" => "DEMO-177", "started_at" => DateTime.to_iso8601(started_at)})

    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    assert File.read!(Path.join(workspace, "unfinished.txt")) == "preserved"
    assert {:ok, %{holds: %{"one" => _}}} = OperatorState.load(path)
    assert :sys.get_state(pid).running == %{}
    assert {:ok, %{holds: %{}}} = Orchestrator.operator_control(name, :release, %{"id" => "one"})
    assert :sys.get_state(pid).blocked == %{}
  end

  test "a failed state write refuses a control action", %{root: root} do
    path = Path.join(root, "not-a-directory")
    File.write!(path, "file")
    name = Module.concat(__MODULE__, :ReadOnlyState)
    start_supervised!({Orchestrator, name: name, operator_state_path: nil})
    :sys.replace_state(name, &%{&1 | operator_state_path: Path.join(path, "operator.json")})
    assert {:error, {:operator_state_write_failed, _}} = Orchestrator.operator_control(name, :pause)
    refute Orchestrator.snapshot(name, 1_000).operator.paused
  end

  test "workpad blockers stay visible in Backlog and artifact reads stay inside the registered workspace", %{root: root} do
    workspace = Path.join(root, "DEMO-177")
    folder = Path.join(workspace, ".ai/work/registered")
    File.mkdir_p!(folder)
    File.mkdir_p!(Path.join(workspace, ".git"))
    File.write!(Path.join(folder, "plan.md"), "# Approved plan")
    File.write!(Path.join(folder, "private.env"), "excluded")

    body =
      "## Symphony Workpad\n\n- Registered artifact folder: #{folder}.\n- Stage: BLOCKED at E2E\n\n### Durable capability blocker\nChromium cannot start.\nRequired owner/operator action: use an approved test runtime.\n\n### Pending gates\nQA remains pending.\n"

    item = OperatorBoard.work_item(raw_issue(body))
    assert item.attention
    assert item.stage == "BLOCKED at E2E"
    assert item.artifacts == ["plan.md"]
    assert item.blocker =~ "approved test runtime"
    refute item.blocker =~ "QA remains pending"
    assert {:ok, "# Approved plan"} = OperatorBoard.artifact("DEMO-177", body, "plan.md")
    assert {:error, :artifact_unavailable} = OperatorBoard.artifact("DEMO-177", body, "../private.env")
    assert {:error, :artifact_unavailable} = OperatorBoard.artifact("DEMO-177", body, "private.env")
    outside = Path.join(root, "outside.md")
    File.write!(outside, "outside")
    File.ln_s!(outside, Path.join(folder, "escape.md"))
    assert {:error, :artifact_unavailable} = OperatorBoard.artifact("DEMO-177", body, "escape.md")
    assert OperatorBoard.workspace_path("../outside") == nil
    assert OperatorBoard.workspace_path(nil) == nil
    File.ln_s!(root, Path.join(root, "ESCAPE"))
    assert OperatorBoard.workspace_path("ESCAPE") == nil
    assert OperatorBoard.changes("MISSING") == "Workspace changes are unavailable."
    File.write!(Path.join(folder, "bad.md"), <<255>>)
    assert {:error, :artifact_unavailable} = OperatorBoard.artifact("DEMO-177", body, "bad.md")
    File.write!(Path.join(folder, "large.md"), String.duplicate("a", 262_145))
    assert {:error, :artifact_unavailable} = OperatorBoard.artifact("DEMO-177", body, "large.md")
    File.write!(Path.join(folder, "empty.json"), "")
    assert {:ok, ""} = OperatorBoard.artifact("DEMO-177", body, "empty.json")
    File.rename!(folder, folder <> "-archived")
    assert OperatorBoard.work_item(raw_issue(body)).artifacts == []
    assert OperatorBoard.artifact("MISSING", body, "plan.md") == {:error, :artifact_unavailable}
  end

  test "work items tolerate an absent checkpoint and reject external issue URLs" do
    item =
      OperatorBoard.work_item(%{
        "id" => "one",
        "identifier" => "DEMO-999",
        "title" => "New item",
        "url" => "javascript:alert(1)"
      })

    refute item.attention
    assert item.workpad == ""
    assert item.url == nil
    assert item.artifacts == []
    assert OperatorBoard.work_item(raw_issue("")).url =~ "https://linear.app/"
  end

  test "current checkpoint headings and owner questions remain visible without inferring gate completion" do
    body = """
    ## Symphony Workpad
    ### Current checkpoint: owner registration-policy decision required
    Planning is complete; implementation has not started.
    ### One owner question
    Should entry require verified email?
    ### Next action
    Record the owner answer, then revise the plan.
    """

    item = OperatorBoard.work_item(raw_issue(body))
    assert item.attention
    assert item.stage == "owner registration-policy decision required"
    assert item.blocker == "Should entry require verified email?"
    assert item.next_action == "Record the owner answer, then revise the plan."
    assert item.decision_status == "waiting_for_owner"
    assert OperatorBoard.decision_status("Decision status: resolved\n" <> body) == "resolved"
    assert OperatorBoard.decision_status("Decision status: waiting_for_owner") == "waiting_for_owner"
    assert OperatorBoard.decision_status("Decision status: none\n" <> body) == "none"
    assert OperatorBoard.decision_status("Decision status: unexpected") == "waiting_for_owner"
    assert OperatorBoard.decision_status("## Symphony Workpad\n### Current checkpoint: owner registration-policy decision required") == "waiting_for_owner"
    assert OperatorBoard.decision_status("## Symphony Workpad\n### Decisions\nEarlier owner approval was required.\n### Current checkpoint: implementing") == "none"

    done = raw_issue("## Symphony Workpad\n### Final gates\nChecks passed.\n### Next action\nMerged.")
    item = OperatorBoard.work_item(%{done | "state" => %{"name" => "Done", "type" => "completed"}})
    refute item.attention
    assert item.stage == nil
    assert item.next_action == "Merged."
  end

  test "canonical next action overrides historical instructions while legacy fallbacks remain readable" do
    historical = """
    - Required owner/operator action: Wait for the former prerequisite.
    ### Next action
    Planner and PM confirmations are now persisted here.
    """

    canonical = "Resume the existing registration and revise the scope."
    body = "## Symphony Workpad\n- Next action: #{canonical}\n" <> historical
    assert OperatorBoard.work_item(raw_issue(body)).next_action == canonical

    body = "## Symphony Workpad\n" <> historical
    assert OperatorBoard.work_item(raw_issue(body)).next_action == "Wait for the former prerequisite."

    body = "## Symphony Workpad\n### Next action\nRead the saved plan."
    assert OperatorBoard.work_item(raw_issue(body)).next_action == "Read the saved plan."
  end

  test "milestone progress uses assigned Linear issues and excludes canceled duplicates" do
    milestone = %{"id" => "milestone", "name" => "Open the inventory workspace", "targetDate" => nil}

    issues =
      for {name, type} <- [{"Done", "completed"}, {"In Progress", "started"}, {"Canceled", "canceled"}, {"Duplicate", "canceled"}] do
        raw_issue("")
        |> Map.put("projectMilestone", milestone)
        |> Map.put("state", %{"name" => name, "type" => type})
        |> OperatorBoard.work_item()
      end

    unassigned = OperatorBoard.work_item(raw_issue(""))
    assert [%{name: "Open the inventory workspace", done: 1, total: 2}] = OperatorBoard.milestones(issues ++ [unassigned])
    assert %{done: 1, total: 3, unassigned: 1} = OperatorBoard.progress(issues ++ [unassigned])

    dependency = %{"type" => "blocks", "issue" => %{"id" => "parent", "identifier" => "DEMO-179", "url" => "javascript:unsafe", "state" => %{"name" => "Todo"}}}
    item = OperatorBoard.work_item(Map.put(raw_issue(""), "inverseRelations", %{"nodes" => [dependency], "pageInfo" => %{"hasNextPage" => true}}))
    assert [%{identifier: "DEMO-179", state: "Todo", url: nil}] = item.dependencies
    assert item.dependencies_incomplete
  end

  test "project polling paginates and refuses repeated cursors", %{root: root} do
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: root, tracker_kind: "linear")

    fetch = fn _query, vars ->
      case vars["after"] do
        nil ->
          {:ok,
           %{
             "data" => %{
               "issues" => %{"nodes" => [raw_issue("")], "pageInfo" => %{"hasNextPage" => true, "endCursor" => "next"}}
             }
           }}

        "next" ->
          {:ok, %{"data" => %{"issues" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}}}}}
      end
    end

    assert {:ok, [_]} = OperatorBoard.fetch_project(fetch)

    repeated = fn _query, _vars ->
      {:ok, %{"data" => %{"issues" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => true, "endCursor" => "same"}}}}}
    end

    assert {:error, :invalid_pagination} = OperatorBoard.fetch_project(repeated)
    assert {:error, :project_read_failed} = OperatorBoard.fetch_project(fn _, _ -> {:error, :offline} end)
  end

  test "board worker caches checkpoints, coalesces refresh, and retains stale evidence on failure" do
    parent = self()

    fetch = fn ->
      send(parent, {:fetch_started, self()})

      receive do
        {:result, result} -> result
      end
    end

    name = Module.concat(__MODULE__, :Board)
    SymphonyElixirWeb.ObservabilityPubSub.subscribe()
    start_supervised!({OperatorBoard, name: name, fetch: fetch, interval: 60_000})
    assert_receive {:fetch_started, task}, 2_000
    assert OperatorBoard.snapshot(name).refreshing
    OperatorBoard.refresh(name)
    assert OperatorBoard.snapshot(name).refreshing
    send(task, {:result, {:ok, [%{id: "board-one", identifier: "DEMO-177"}]}})
    assert finished_refresh(name).issues == [%{id: "board-one", identifier: "DEMO-177"}]
    OperatorBoard.refresh(name)
    assert_receive {:fetch_started, failed_task}, 2_000
    send(failed_task, {:result, {:error, :offline}})
    state = finished_refresh(name)
    assert state.error =~ "stale"
    assert state.issues == [%{id: "board-one", identifier: "DEMO-177"}]
    OperatorBoard.refresh(name)
    assert_receive {:fetch_started, crashed_task}, 2_000
    Process.exit(crashed_task, :kill)
    assert finished_refresh(name).error =~ "disabled"
    assert OperatorBoard.snapshot(__MODULE__.MissingBoard).issues == []
    assert OperatorBoard.start_link() == :ignore
    assert OperatorBoard.fetch_project() == {:error, :operator_board_requires_linear}
  end

  test "a fresh successful board response records the active run checkpoint", %{root: root} do
    alias SymphonyElixir.RunHistory

    write_workflow_file!(Workflow.workflow_file_path(),
      workspace_root: root,
      tracker_endpoint: "http://127.0.0.1:9/graphql",
      tracker_project_slug: "checkpoint-fixture"
    )

    {:ok, path} = SymphonyElixir.PathSafety.canonicalize(Path.join(root, "history"))
    start_supervised!({RunHistory, path: path})
    issue = %{id: "history-issue", identifier: "DEMO-178", title: "Public website"}
    {:ok, run_id} = RunHistory.start_run(issue)
    revision = DateTime.utc_now() |> DateTime.add(1, :second) |> DateTime.to_iso8601()

    item = %{
      id: issue.id,
      identifier: issue.identifier,
      workpad_updated_at: revision,
      stage: "Planning",
      next_action: "Write the public-page plan."
    }

    name = Module.concat(__MODULE__, :CheckpointBoard)
    SymphonyElixirWeb.ObservabilityPubSub.subscribe()
    start_supervised!({OperatorBoard, name: name, fetch: fn -> {:ok, [item]} end, interval: 60_000})
    assert finished_refresh(name).error == nil
    assert %{events: [event]} = RunHistory.events(run_id, kind: "checkpoint")
    assert event.text =~ "Write the public-page plan."

    OperatorBoard.refresh(name)
    assert finished_refresh(name).error == nil
    assert %{events: [_]} = RunHistory.events(run_id, kind: "checkpoint")
  end

  test "unsupported decisions and irrelevant Linear relations do not become actionable" do
    issue =
      raw_issue("## Symphony Workpad\nDecision status: waiting for owner")
      |> Map.put("inverseRelations", %{"nodes" => [%{"type" => "related", "issue" => %{"id" => "other"}}]})

    assert %{decision: nil, decision_error: :invalid_decision, dependencies: []} = OperatorBoard.work_item(issue)
    assert OperatorBoard.review_token(%{"reason" => "unknown"}) == nil
  end

  test "board actions report unavailable when the board process is absent" do
    item = OperatorBoard.work_item(raw_issue(""))
    assert {:error, :operator_board_unavailable} = OperatorBoard.verify(item.id)
    assert {:error, :operator_board_unavailable} = OperatorBoard.continue_intake(Orchestrator)
    assert {:error, :operator_board_unavailable} = OperatorBoard.requeue_review(item, "hold", "")
    assert {:error, :operator_board_unavailable} = OperatorBoard.resume(item, "note")
  end

  test "a runtime blocker makes its issue visible and a missing runtime preserves the Linear result" do
    item = OperatorBoard.work_item(raw_issue(""))
    runtime = Process.whereis(Orchestrator)
    original = :sys.get_state(runtime)
    on_exit(fn -> :sys.replace_state(runtime, fn _ -> original end) end)
    blocker = %{error: "Worker needs a decision", scope_id: :memory}
    :sys.replace_state(runtime, &%{&1 | blocked: %{item.id => blocker}})
    SymphonyElixirWeb.ObservabilityPubSub.subscribe()
    board = start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end})
    assert [%{attention: true, stage: "Waiting for operator input", blocker: "Worker needs a decision"}] = finished_refresh(board).issues
    assert Process.unregister(Orchestrator)

    try do
      OperatorBoard.refresh(board)
      assert finished_refresh(board).issues == [item]
    after
      Process.register(runtime, Orchestrator)
    end
  end

  defp finished_refresh(name, attempts \\ 10)
  defp finished_refresh(_name, 0), do: flunk("Board did not finish refreshing")

  defp finished_refresh(name, attempts) do
    assert_receive :observability_updated, 2_000
    state = OperatorBoard.snapshot(name)
    if state.refreshing, do: finished_refresh(name, attempts - 1), else: state
  end

  defp raw_issue(body) do
    %{
      "id" => "one",
      "identifier" => "DEMO-177",
      "title" => "Foundation",
      "updatedAt" => "2026-11-04T20:00:00Z",
      "url" => "https://linear.app/fixtures/issue/DEMO-177",
      "state" => %{"name" => "Backlog", "type" => "backlog"},
      "comments" => %{
        "nodes" => [%{"id" => "workpad-one", "body" => body, "updatedAt" => "2026-11-04T20:00:00Z"}],
        "pageInfo" => %{"hasNextPage" => false}
      }
    }
  end
end
