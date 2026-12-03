defmodule SymphonyElixir.OperatorDecisionTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{AgentRuntimeSupervisor, BacklogReview, OperatorBoard}
  alias SymphonyElixir.{OperatorDecision, OperatorRequest, OperatorScope, OperatorState}

  defmodule EmptyLinear do
    def fetch_issues_by_states(_states), do: {:ok, []}
    def fetch_issues_by_ids(_ids), do: {:ok, []}
  end

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-decision-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    workflow_opts = [workspace_root: root, tracker_kind: "memory", poll_interval_ms: 600_000]
    write_workflow_file!(Workflow.workflow_file_path(), workflow_opts)
    server = __MODULE__.Scheduler
    path = Path.join(root, ".symphony/operator-state.json")
    scheduler = start_scheduler(server, path, &fixture_scope/0)
    assert {:ok, _} = Orchestrator.operator_control(server, :pause)
    issue = raw_issue()
    initial = %{issue: issue, receipt: nil, log: [], fail: %{}, after_record: nil, after_resolve: nil}
    fixture = start_supervised!({Agent, fn -> initial end})

    opts = [
      orchestrator: server,
      scope: &fixture_scope/0,
      query: fn query, vars -> Agent.get_and_update(fixture, &respond(&1, query, vars)) end,
      board: fn -> %{error: nil, verifying: false, verification_error: nil} end,
      refresh: fn -> :ok end
    ]

    on_exit(fn -> File.rm_rf!(root) end)

    %{
      root: root,
      path: path,
      server: server,
      scheduler: scheduler,
      fixture: fixture,
      item: OperatorBoard.work_item(issue),
      opts: opts
    }
  end

  test "only an explicit current structured decision can be answered", %{item: item} do
    assert {:ok, decision} = OperatorDecision.parse(item.workpad)
    assert decision.id == "registration-policy"
    assert decision.recommended == "1"
    assert Enum.map(decision.options, & &1.id) == ["1", "2"]
    assert OperatorDecision.parse("Decision status: resolved\n" <> item.workpad) == :none
    assert OperatorDecision.parse("Decision status: none\n" <> item.workpad) == :none
    assert OperatorDecision.parse("### One owner question\nChoose a policy.") == :none
    assert {:error, :invalid_decision_status} = OperatorDecision.parse("Decision status: maybe\n" <> item.workpad)
    assert {:error, :invalid_decision} = OperatorDecision.parse(item.workpad <> "\n" <> item.workpad)
    assert {:error, :invalid_decision} = OperatorDecision.parse(item.workpad <> "\n```symphony-decision\n")
    assert {:error, :invalid_decision} = OperatorDecision.parse(nil)
  end

  test "malformed request and operation addresses have no provider side effects", context do
    assert {:error, :invalid_decision} = OperatorDecision.choose(nil, "1")
    assert {:error, :invalid_decision} = OperatorDecision.submit(context.item, "missing", :browser, context.opts)
    assert {:error, :scope_unavailable} = OperatorDecision.submit(context.item, "1", :browser)
    assert {:error, :decision_operation_not_found} = OperatorDecision.operation("invalid")
    assert {:error, :decision_operation_not_found} = OperatorDecision.reconcile("invalid")
    assert {:error, :scope_unavailable} = OperatorDecision.operation("4d976dfa-0b38-4036-8eb5-74f0023d637c")
    assert {:error, :scope_unavailable} = OperatorDecision.operations()
    scope = fn -> {:ok, %{id: String.duplicate("1", 64), tracker_project: "wrong-project"}} end
    assert {:error, :scope_unavailable} = OperatorDecision.submit(context.item, "1", :browser, Keyword.put(context.opts, :scope, scope))
    assert mutations(Agent.get(context.fixture, & &1)) == []
  end

  test "malformed, excessive, unknown and nonsequential options fail closed" do
    for invalid <- [
          ["not a decision"],
          put_in(decision(), ["options", Access.at(0)], nil),
          Map.put(decision(), "extra", true),
          Map.put(decision(), "question", String.duplicate("a", 401)),
          Map.put(decision(), "recommended", "9"),
          Map.put(decision(), "id", "not a slug"),
          Map.put(decision(), "options", [hd(decision()["options"])]),
          put_in(decision(), ["options", Access.at(1), "id"], "3"),
          put_in(decision(), ["options", Access.at(0), "label"], String.duplicate("a", 81)),
          put_in(decision(), ["options", Access.at(0), "description"], String.duplicate("a", 701)),
          put_in(decision(), ["options", Access.at(0), "extra"], true)
        ] do
      assert {:error, :invalid_decision} = OperatorDecision.parse(workpad(invalid))
    end

    oversized = %{
      decision()
      | "question" => String.duplicate("😀", 400),
        "options" => Enum.map(1..3, &%{"id" => to_string(&1), "label" => "Option", "description" => String.duplicate("😀", 700)})
    }

    assert {:error, :invalid_decision} = OperatorDecision.parse(workpad(oversized))
  end

  test "record, checkpoint, then Todo are confirmed while unrelated work and intake pause remain", context do
    runtime = fn -> %{operator: %{error: nil, holds: %{}, paused: true}, running: [%{issue_id: "other"}], retrying: []} end
    assert {:ok, :queued} = choose(context, "2", runtime: runtime)
    state = Agent.get(context.fixture, & &1)
    assert mutations(state) == ["SymphonyOwnerDecisionRecord", "SymphonyOwnerDecisionResolve", "SymphonyOwnerDecisionQueue"]
    assert state.issue["state"] == %{"id" => "todo", "name" => "Todo", "type" => "unstarted"}
    assert state.receipt["body"] =~ "Selected: 2. Manual review"
    assert state.receipt["body"] =~ "Source: paired Telegram operator"
    assert state.receipt["id"] =~ ~r/^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/
    body = hd(state.issue["comments"]["nodes"])["body"]
    assert String.ends_with?(body, context.item.workpad)
    assert OperatorBoard.decision_status(body) == "resolved"
    assert OperatorDecision.parse(body) == :none
    assert Orchestrator.snapshot(context.server, 1_000).operator.paused
    assert :sys.get_state(context.scheduler).decision_leases == %{}
  end

  test "first answer survives retries, conflicting taps and Workpad annotations", context do
    assert {:ok, :queued} = choose(context, "1")
    assert {:ok, :queued} = choose(context, "1")
    assert {:error, :decision_already_answered} = choose(context, "2")
    assert length(mutations(Agent.get(context.fixture, & &1))) == 3

    changed = %{context.item | workpad: context.item.workpad <> "\nAn additional note."}

    Agent.update(context.fixture, fn state ->
      issue = put_workpad(state.issue, changed.workpad, context.item.workpad_updated_at)
      %{state | issue: Map.put(issue, "state", %{"id" => "backlog", "name" => "Backlog", "type" => "backlog"})}
    end)

    assert {:error, :decision_already_answered} = OperatorDecision.choose(changed, "2", context.opts)
    assert {:ok, :recorded, :workpad_changed} = OperatorDecision.choose(changed, "1", context.opts)
    assert length(mutations(Agent.get(context.fixture, & &1))) == 3
  end

  test "a written receipt is recovered after timeout without another creation", context do
    fail(context, "SymphonyOwnerDecisionRecord", :timeout_written)
    assert {:ok, :queued} = choose(context, "1")
    assert Enum.count(mutations(Agent.get(context.fixture, & &1)), &(&1 == "SymphonyOwnerDecisionRecord")) == 1
  end

  test "an unconfirmed receipt stops all checkpoint and state writes", context do
    fail(context, "SymphonyOwnerDecisionRecord", :error)
    assert {:error, :answer_receipt_unconfirmed} = choose(context, "1")
    assert mutations(Agent.get(context.fixture, & &1)) == ["SymphonyOwnerDecisionRecord"]
    assert Agent.get(context.fixture, & &1.issue["state"]["name"]) == "Backlog"
  end

  test "receipt lookup failure is not treated as absence", context do
    fail(context, "SymphonyOwnerDecisionReceipt", :error)
    assert {:error, :answer_receipt_unavailable} = choose(context, "1")
    assert mutations(Agent.get(context.fixture, & &1)) == []
  end

  test "partial GraphQL results with errors never authorize a write", context do
    fail(context, "SymphonyOwnerDecisionReceipt", :partial_error)
    assert {:error, :answer_receipt_unavailable} = choose(context, "1")
    fail(context, "SymphonyOwnerDecisionReceipt", nil)
    fail(context, "SymphonyOwnerDecisionIssue", :partial_error)
    assert {:error, :issue_refresh_failed} = choose(context, "1")
    assert mutations(Agent.get(context.fixture, & &1)) == []
  end

  test "stale revision, Workpad, incomplete comments, moved scope and terminal state never write", context do
    initial = Agent.get(context.fixture, & &1.issue)

    variations = [
      Map.put(initial, "updatedAt", "changed"),
      put_workpad(initial, context.item.workpad <> "\nChanged", "new"),
      put_in(initial, ["comments", "pageInfo", "hasNextPage"], true),
      put_in(initial, ["comments", "nodes"], [nil]),
      put_in(initial, ["state", "id"], nil),
      put_in(initial, ["project", "slugId"], "other-project"),
      Map.put(initial, "archivedAt", "2026-11-08T20:00:00Z"),
      Map.put(initial, "state", %{"id" => "done", "name" => "Done", "type" => "completed"})
    ]

    for issue <- variations do
      Agent.update(context.fixture, &%{&1 | issue: issue})
      assert {:error, _} = choose(context, "1")
    end

    assert mutations(Agent.get(context.fixture, & &1)) == []
  end

  test "target running or retrying is rejected before querying Linear", context do
    :sys.replace_state(context.scheduler, &%{&1 | running: %{context.item.id => %{}}})
    assert {:error, :issue_active} = choose(context, "1")
    :sys.replace_state(context.scheduler, &%{&1 | running: %{}, retry_attempts: %{context.item.id => %{}}})
    assert {:error, :issue_active} = choose(context, "1")
    :sys.replace_state(context.scheduler, &%{&1 | retry_attempts: %{}})
    assert Agent.get(context.fixture, & &1.log) == []
  end

  test "operator hold preserves the answer and checkpoint without promotion or releasing the hold", context do
    :sys.replace_state(context.scheduler, fn state ->
      %{state | operator: %{state.operator | holds: %{context.item.id => %{"reason" => "Wait for me"}}}}
    end)

    assert {:ok, :recorded, :issue_held_or_active} = choose(context, "1")
    assert Map.has_key?(Orchestrator.snapshot(context.server, 1_000).operator.holds, context.item.id)
    assert mutations(Agent.get(context.fixture, & &1)) == ["SymphonyOwnerDecisionRecord", "SymphonyOwnerDecisionResolve"]
  end

  test "decision-only labels are removed while unrelated labels remain", context do
    labels = [
      %{"id" => "decision", "name" => "needs-decision"},
      %{"id" => "human-decision", "name" => "human-decision"},
      %{"id" => "ui", "name" => "UI"}
    ]

    Agent.update(context.fixture, &%{&1 | issue: put_in(&1.issue, ["labels", "nodes"], labels)})
    assert {:ok, :queued} = choose(context, "1")
    assert Agent.get(context.fixture, & &1.issue["labels"]["nodes"]) == [%{"id" => "ui", "name" => "UI"}]
  end

  test "a broad human hold and incomplete label lists remain recorded-only", context do
    labels = [%{"id" => "hold", "name" => "needs-human"}]
    Agent.update(context.fixture, &%{&1 | issue: put_in(&1.issue, ["labels", "nodes"], labels)})
    assert {:ok, :recorded, :issue_held} = choose(context, "1")

    Agent.update(context.fixture, fn state ->
      issue = put_in(state.issue, ["labels", "nodes"], [])
      %{state | issue: put_in(issue, ["labels", "pageInfo", "hasNextPage"], true)}
    end)

    assert {:ok, :recorded, :answer_labels_unconfirmed} = choose(context, "1")
    assert Agent.get(context.fixture, & &1.issue["state"]["name"]) == "Backlog"
  end

  test "unhealthy operator state prevents every provider write", context do
    :sys.replace_state(context.scheduler, &%{&1 | operator_state_error: :invalid_operator_state})
    assert {:error, :invalid_operator_state} = choose(context, "1")
    assert mutations(Agent.get(context.fixture, & &1)) == []
    assert Orchestrator.snapshot(context.server, 1_000).operator.error == :invalid_operator_state
  end

  test "answered dependency-blocked work becomes eligible for PM review after its dependency completes", context do
    dependency = %{"type" => "blocks", "issue" => %{"id" => "dependency", "state" => %{"name" => "Todo", "type" => "unstarted"}}}

    Agent.update(context.fixture, fn state ->
      issue = put_in(state.issue, ["inverseRelations", "nodes"], [dependency])
      labels = [%{"id" => "decision", "name" => "needs-decision"}, %{"id" => "feature", "name" => "Feature"}]
      %{state | issue: put_in(issue, ["labels", "nodes"], labels)}
    end)

    assert {:ok, :recorded, :dependencies_pending} = choose(context, "1")
    answered = Agent.get(context.fixture, & &1.issue)
    assert answered["labels"]["nodes"] == [%{"id" => "feature", "name" => "Feature"}]
    refute BacklogReview.eligible?(answered, OperatorState.default())
    ready = put_in(answered, ["inverseRelations", "nodes", Access.at(0), "issue", "state"], %{"name" => "Done", "type" => "completed"})
    assert BacklogReview.eligible?(ready, OperatorState.default())
  end

  test "uncertain decision-label cleanup keeps the answer without a Todo write", context do
    labels = [%{"id" => "decision", "name" => "human-decision"}]
    Agent.update(context.fixture, &%{&1 | issue: put_in(&1.issue, ["labels", "nodes"], labels)})
    fail(context, "SymphonyOwnerDecisionLabels", :error)
    assert {:ok, :recorded, :answer_labels_unconfirmed} = choose(context, "1")
    refute "SymphonyOwnerDecisionQueue" in mutations(Agent.get(context.fixture, & &1))
    fresh_item = context.fixture |> Agent.get(& &1.issue) |> OperatorBoard.work_item()
    assert fresh_item.decision != nil
    assert fresh_item.decision_status == "waiting_for_owner"
    assert {:error, :decision_already_answered} = OperatorDecision.choose(fresh_item, "2", context.opts)
    fail(context, "SymphonyOwnerDecisionLabels", :timeout_written)
    assert {:ok, [operation]} = OperatorDecision.operations(context.opts)
    assert {:ok, %{status: :queued}} = OperatorDecision.reconcile(operation.operation_id, context.opts)
    writes = mutations(Agent.get(context.fixture, & &1))

    assert Enum.find_index(writes, &(&1 == "SymphonyOwnerDecisionLabels")) <
             Enum.find_index(writes, &(&1 == "SymphonyOwnerDecisionResolve"))
  end

  test "a reserved issue is excluded from normal dispatch without adding a user hold", context do
    issue = %Issue{id: context.item.id, identifier: "DEMO-179", title: "Account", state: "Todo"}
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
    assert {:ok, token} = Orchestrator.decision_reservation(context.server, :acquire, context.item.id)
    assert {:ok, _} = Orchestrator.operator_control(context.server, :continue_intake)
    send(context.scheduler, :run_poll_cycle)
    snapshot = Orchestrator.snapshot(context.server, 1_000)
    assert snapshot.running == []
    assert snapshot.operator.holds == %{}
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [])
    assert :ok = Orchestrator.decision_reservation(context.server, :release, context.item.id, token)
  end

  test "a reservation is passed to backlog review as a temporary hold", context do
    original_client = Application.get_env(:symphony_elixir, :linear_client_module)
    Application.put_env(:symphony_elixir, :linear_client_module, EmptyLinear)

    on_exit(fn ->
      if original_client,
        do: Application.put_env(:symphony_elixir, :linear_client_module, original_client),
        else: Application.delete_env(:symphony_elixir, :linear_client_module)
    end)

    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: context.root, poll_interval_ms: 600_000)
    path = Workflow.workflow_file_path()
    File.write!(path, String.replace(File.read!(path), "agent:\n", "agent:\n  backlog_review_enabled: true\n"))
    WorkflowStore.force_reload()
    parent = self()

    review = fn operator ->
      send(parent, {:review_holds, operator.holds})
      {:ok, %{decision: "none", reason: "Held issue is excluded"}}
    end

    :sys.replace_state(context.scheduler, &%{&1 | backlog_review_fun: review})
    assert {:ok, token} = Orchestrator.decision_reservation(context.server, :acquire, context.item.id)
    assert {:ok, _} = Orchestrator.operator_control(context.server, :continue_intake)
    send(context.scheduler, :run_poll_cycle)
    assert_receive {:review_holds, holds}, 1_000
    assert holds[context.item.id]["reason"] == "Owner decision is being recorded"
    assert Orchestrator.snapshot(context.server, 1_000).operator.holds == %{}
    assert :ok = Orchestrator.decision_reservation(context.server, :release, context.item.id, token)
  end

  test "pending and incomplete dependencies keep the answered issue in Backlog", context do
    dependency = %{"type" => "blocks", "issue" => %{"id" => "dependency", "state" => %{"name" => "Todo", "type" => "unstarted"}}}
    Agent.update(context.fixture, &%{&1 | issue: put_in(&1.issue, ["inverseRelations", "nodes"], [dependency])})
    assert {:ok, :recorded, :dependencies_pending} = choose(context, "1")

    Agent.update(context.fixture, fn state ->
      issue = put_in(state.issue, ["inverseRelations", "nodes"], [])
      %{state | issue: put_in(issue, ["inverseRelations", "pageInfo", "hasNextPage"], true)}
    end)

    assert {:ok, :recorded, :dependencies_pending} = choose(context, "1")
    Agent.update(context.fixture, &%{&1 | issue: put_in(&1.issue, ["inverseRelations", "pageInfo", "hasNextPage"], false)})
    assert {:ok, :recorded, :checkpoint_changed} = choose(context, "1")
    assert mutations(Agent.get(context.fixture, & &1)) == ["SymphonyOwnerDecisionRecord", "SymphonyOwnerDecisionResolve"]
  end

  test "host verification activity or failed health permits recording only", context do
    item = %{context.item | host_receipt_required: true}
    context = %{context | item: item}
    board = fn -> %{error: nil, verifying: true, verification_error: nil} end
    assert {:ok, :recorded, :operator_or_verification_unavailable} = choose(context, "1", board: board)
    assert {:ok, :recorded, :operator_or_verification_unavailable} = choose(context, "1", board: fn -> %{error: "stale"} end)
    assert {:ok, :recorded, :host_verification_required} = OperatorDecision.choose(item, "1", context.opts ++ [verification: fn _ -> nil end])
    assert Agent.get(context.fixture, & &1.issue["state"]["name"]) == "Backlog"
  end

  test "an edit after receipt creation remains untouched and the answer stays recorded", context do
    Agent.update(context.fixture, &%{&1 | after_record: fn issue -> put_workpad(issue, context.item.workpad <> "\nOwner changed scope.", "changed") end})
    assert {:ok, :recorded, :workpad_changed} = choose(context, "1")
    state = Agent.get(context.fixture, & &1)
    assert mutations(state) == ["SymphonyOwnerDecisionRecord"]
    assert hd(state.issue["comments"]["nodes"])["body"] =~ "Owner changed scope."
  end

  test "loss of reservation after recording stops subsequent mutations", context do
    revoke = fn issue ->
      :sys.replace_state(context.scheduler, &%{&1 | decision_leases: %{}})
      issue
    end

    Agent.update(context.fixture, &%{&1 | after_record: revoke})
    assert {:error, :decision_reservation_lost} = choose(context, "1")
    assert mutations(Agent.get(context.fixture, & &1)) == ["SymphonyOwnerDecisionRecord"]
    assert {:ok, [operation]} = OperatorDecision.operations(context.opts)
    assert operation.pending_step == :receipt
    assert {:ok, %{status: :queued}} = OperatorDecision.reconcile(operation.operation_id, context.opts)
  end

  test "failed Workpad write leaves a reusable receipt and never reports queued", context do
    fail(context, "SymphonyOwnerDecisionResolve", :error)
    assert {:ok, :recorded, :workpad_update_unconfirmed} = choose(context, "1")
    fail(context, "SymphonyOwnerDecisionResolve", nil)
    assert {:ok, :queued} = choose(context, "1")
    assert Enum.count(mutations(Agent.get(context.fixture, & &1)), &(&1 == "SymphonyOwnerDecisionRecord")) == 1
  end

  test "status failure is confirmed rather than reported as queued", context do
    fail(context, "SymphonyOwnerDecisionQueue", :error)
    assert {:ok, :recorded, :queue_update_unconfirmed} = choose(context, "1")
    fail(context, "SymphonyOwnerDecisionQueue", :timeout_written)
    assert {:ok, :queued} = choose(context, "1")
  end

  for {step, operation} <- [
        receipt: "SymphonyOwnerDecisionRecord",
        labels: "SymphonyOwnerDecisionLabels",
        workpad: "SymphonyOwnerDecisionResolve",
        queue: "SymphonyOwnerDecisionQueue"
      ] do
    test "restart reconciles the saved #{step} by its original operation ID", context do
      label = %{"id" => "decision", "name" => "needs-decision"}
      Agent.update(context.fixture, &put_in(&1.issue["labels"]["nodes"], [label]))
      fail(context, unquote(operation), :timeout_after_saved)

      assert {:ok, %{operation_id: id, status: :answer_saved, pending_step: step, receipt: receipt}} =
               OperatorDecision.submit(context.item, "1", :browser, context.opts)

      assert step == unquote(step)
      assert %{source: "browser", answer: "1"} = receipt
      assert {:error, :decision_operation_pending} = Orchestrator.decision_reservation(context.server, :acquire, context.item.id)

      stop_supervised!(Orchestrator)
      start_scheduler(context.server, context.path, &fixture_scope/0)
      assert Orchestrator.snapshot(context.server, 1_000).operator.holds[context.item.id]["decision_operation_id"] == id

      if step in [:workpad, :queue] do
        assert :none = OperatorDecision.parse(Agent.get(context.fixture, &hd(&1.issue["comments"]["nodes"])["body"]))
      end

      fail(context, "SymphonyOwnerDecisionIssue", nil)
      assert {:ok, %{status: :queued, workpad: :confirmed, queue: :confirmed, receipt: ^receipt}} = OperatorDecision.reconcile(id, context.opts)
      assert {:ok, %{status: :queued}} = OperatorDecision.reconcile(id, context.opts)
      assert {:ok, %{decision_operations: %{^id => %{"pending" => nil}}}} = OperatorState.load(context.path)

      assert mutations(Agent.get(context.fixture, & &1)) == [
               "SymphonyOwnerDecisionRecord",
               "SymphonyOwnerDecisionLabels",
               "SymphonyOwnerDecisionResolve",
               "SymphonyOwnerDecisionQueue"
             ]

      assert Orchestrator.snapshot(context.server, 1_000).operator.holds == %{}
    end
  end

  test "a receipt saved before a restart retains its winner but a later issue edit stops replay", context do
    fail(context, "SymphonyOwnerDecisionResolve", :timeout_after_saved)

    assert {:ok, %{operation_id: id, pending_step: :workpad, receipt: receipt}} =
             OperatorDecision.submit(context.item, "1", :telegram, context.opts)

    original = Agent.get(context.fixture, &mutations/1)
    stop_supervised!(Orchestrator)
    start_scheduler(context.server, context.path, &fixture_scope/0)
    fail(context, "SymphonyOwnerDecisionIssue", nil)
    Agent.update(context.fixture, &update_in(&1.issue, fn issue -> %{issue | "title" => "Human update", "updatedAt" => "newer"} end))

    other_scope = fn -> {:ok, %{id: String.duplicate("2", 64), tracker_project: "project"}} end
    assert {:error, :decision_operation_not_found} = OperatorDecision.reconcile(id, Keyword.put(context.opts, :scope, other_scope))
    assert {:ok, %{status: :conflict, reason: :checkpoint_changed, receipt: ^receipt}} = OperatorDecision.reconcile(id, context.opts)
    assert {:ok, %{status: :conflict, receipt: ^receipt}} = OperatorDecision.reconcile(id, context.opts)
    assert Agent.get(context.fixture, &mutations/1) == original
    assert Agent.get(context.fixture, & &1.issue["title"]) == "Human update"
    assert Agent.get(context.fixture, & &1.issue["state"]["name"]) == "Backlog"
  end

  test "a scope change between restoring the journal and reading the provider refuses the action", context do
    fail(context, "SymphonyOwnerDecisionQueue", :error)
    assert {:ok, %{operation_id: id, receipt: receipt}} = OperatorDecision.submit(context.item, "1", :browser, context.opts)
    original = Agent.get(context.fixture, &mutations/1)
    original_scope = Keyword.fetch!(context.opts, :scope)
    counter = start_supervised!({Agent, fn -> 0 end}, id: :scope_counter)

    changed = fn ->
      if Agent.get_and_update(counter, &{&1, &1 + 1}) < 3,
        do: original_scope.(),
        else: {:ok, %{id: String.duplicate("2", 64), tracker_project: "project"}}
    end

    assert {:ok, %{reason: :decision_operation_scope_mismatch, receipt: ^receipt}} =
             OperatorDecision.reconcile(id, Keyword.put(context.opts, :scope, changed))

    assert Agent.get(context.fixture, &mutations/1) == original

    for {next_scope, reason} <- [
          {{:error, :scope_unavailable}, :scope_unavailable},
          {{:ok, %{id: String.duplicate("2", 64), tracker_project: "project"}}, :decision_operation_scope_mismatch}
        ] do
      :sys.replace_state(counter, fn _ -> 0 end)
      scope = fn -> if Agent.get_and_update(counter, &{&1, &1 + 1}) == 0, do: original_scope.(), else: next_scope end
      assert {:error, ^reason} = OperatorDecision.reconcile(id, Keyword.put(context.opts, :scope, scope))
    end
  end

  test "raw workflows sharing a root only inspect and enforce their own decision holds", context do
    prior_client = Application.fetch_env(:symphony_elixir, :linear_client_module)
    Application.put_env(:symphony_elixir, :linear_client_module, SymphonyElixir.Tracker.Memory)
    on_exit(fn -> restore_linear_client(prior_client) end)

    scope_a_path = Workflow.workflow_file_path()
    scope_b_path = Path.join(Path.dirname(scope_a_path), "OTHER-WORKFLOW.md")
    stop_supervised!(Orchestrator)
    use_raw_workflow(scope_a_path, context.root, "project")
    start_scheduler(context.server, context.path, &OperatorScope.current/0)
    opts = Keyword.delete(context.opts, :scope)

    fail(context, "SymphonyOwnerDecisionResolve", :error)

    assert {:ok, %{operation_id: operation_a, pending_step: :workpad, receipt: receipt_a}} =
             OperatorDecision.submit(context.item, "1", :browser, opts)

    assert {:ok, %{id: scope_a}} = OperatorScope.current()
    issue_id = context.item.id
    assert Orchestrator.snapshot(context.server, 1_000).operator.holds[issue_id]["decision_operation_id"] == operation_a
    assert {:ok, lease_a} = Orchestrator.decision_reservation(context.server, :acquire, issue_id, operation_a)
    assert {:ok, %{decision_operations: %{^operation_a => entry_a}}} = OperatorState.load(context.path)
    provider_a = Agent.get(context.fixture, & &1)

    use_raw_workflow(scope_b_path, context.root, "moved-project")
    assert {:ok, %{id: scope_b}} = OperatorScope.current()
    refute scope_b == scope_a
    original_opts = Keyword.put(opts, :expected_scope, scope_a)
    assert {:error, :scope_unavailable} = OperatorDecision.address(context.item, original_opts)
    assert {:error, :scope_unavailable} = OperatorDecision.operation(operation_a, original_opts)
    assert {:error, :scope_unavailable} = OperatorDecision.operations(original_opts)
    assert {:error, :scope_unavailable} = OperatorDecision.reconcile(operation_a, original_opts)
    assert {:error, :scope_unavailable} = OperatorDecision.submit(context.item, "2", :telegram, original_opts)
    assert Agent.get(context.fixture, & &1) == provider_a
    assert_foreign_decision_hidden(context, opts, operation_a, scope_a)
    assert {:error, :decision_reservation_lost} = Orchestrator.decision_reservation(context.server, :validate, issue_id, lease_a)

    assert {:error, :decision_reservation_lost} =
             Orchestrator.operator_control(context.server, :decision_operation_put, %{"entry" => entry_a, "token" => lease_a})

    assert {:error, :decision_operation_not_found} = Orchestrator.decision_reservation(context.server, :acquire, issue_id, operation_a)
    assert {:ok, lease_b} = Orchestrator.decision_reservation(context.server, :acquire, issue_id)
    assert :ok = Orchestrator.decision_reservation(context.server, :release, issue_id, lease_b)

    stop_supervised!(Orchestrator)
    scheduler_b = start_scheduler(context.server, context.path, &OperatorScope.current/0)
    assert_foreign_decision_hidden(context, opts, operation_a, scope_a)
    moved = %Issue{id: issue_id, identifier: "MOVED-1", title: "Moved issue", state: "Todo", dispatchable: true}
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [moved])
    assert {:ok, _} = Orchestrator.operator_control(context.server, :continue_intake)
    send(scheduler_b, :run_poll_cycle)
    assert_issue_admitted(context.server, issue_id)

    stop_supervised!(Orchestrator)
    Application.delete_env(:symphony_elixir, :memory_tracker_issues)
    start_scheduler(context.server, context.path, &OperatorScope.current/0)
    assert {:ok, _} = Orchestrator.operator_control(context.server, :pause)
    issue_b = %{raw_issue() | "identifier" => "MOVED-1", "project" => %{"slugId" => "moved-project"}}
    Agent.update(context.fixture, &%{&1 | issue: issue_b, receipt: nil, log: []})

    assert {:ok, %{operation_id: operation_b, pending_step: :workpad}} =
             OperatorDecision.submit(OperatorBoard.work_item(issue_b), "2", :telegram, opts)

    assert {:ok, %{decision_operations: %{^operation_a => _, ^operation_b => _}}} = OperatorState.load(context.path)
    assert {:ok, [%{operation_id: ^operation_b}]} = OperatorDecision.operations(opts)
    assert {:error, :decision_operation_not_found} = OperatorDecision.reconcile(operation_a, opts)

    stop_supervised!(Orchestrator)
    use_raw_workflow(scope_a_path, context.root, "project")
    Agent.update(context.fixture, fn _ -> provider_a end)
    start_scheduler(context.server, context.path, &OperatorScope.current/0)
    assert {:ok, [%{operation_id: ^operation_a}]} = OperatorDecision.operations(opts)
    assert {:error, :decision_operation_not_found} = OperatorDecision.reconcile(operation_b, opts)

    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [context.item]} end})
    fail(context, "SymphonyOwnerDecisionResolve", nil)
    scoped_opts = opts |> Keyword.delete(:board) |> Keyword.put(:expected_scope, scope_a)
    assert {:ok, %{status: :queued, receipt: ^receipt_a}} = OperatorDecision.reconcile(operation_a, scoped_opts)
    assert Enum.count(Agent.get(context.fixture, &mutations/1), &(&1 == "SymphonyOwnerDecisionRecord")) == 1
    refute Map.has_key?(Orchestrator.snapshot(context.server, 1_000).operator.holds, issue_id)
  end

  test "Todo observed with a newer issue edit retains separate queue evidence", context do
    fail(context, "SymphonyOwnerDecisionQueue", :timeout_after_saved)

    assert {:ok, %{operation_id: id, pending_step: :queue, receipt: receipt}} =
             OperatorDecision.submit(context.item, "2", :browser, context.opts)

    fail(context, "SymphonyOwnerDecisionIssue", nil)
    Agent.update(context.fixture, &update_in(&1.issue, fn issue -> %{issue | "title" => "Human update", "updatedAt" => "newer"} end))

    assert {:ok, result} = OperatorDecision.reconcile(id, context.opts)
    assert %{status: :conflict, reason: :checkpoint_changed, queue: :changed} = result
    assert %{observed: %{state: "Todo"}, receipt: ^receipt} = result

    assert Enum.count(Agent.get(context.fixture, &mutations/1), &(&1 == "SymphonyOwnerDecisionQueue")) == 1
  end

  test "a receipt edited to another valid choice cannot replace the confirmed winner", context do
    assert {:ok, %{operation_id: id, receipt: receipt}} = OperatorDecision.submit(context.item, "1", :browser, context.opts)

    Agent.update(
      context.fixture,
      &update_in(&1.receipt["body"], fn body ->
        body
        |> String.replace("Selected: 1. Open registration\nAnyone can create an account.", "Selected: 2. Manual review\nAn owner approves each workspace.")
        |> String.replace(~s("answer":"1"), ~s("answer":"2"))
      end)
    )

    assert {:ok, %{status: :conflict, reason: :answer_receipt_conflict, receipt: ^receipt}} = OperatorDecision.reconcile(id, context.opts)
  end

  test "a newer edit between journaling and the final read prevents the first write", context do
    query = Keyword.fetch!(context.opts, :query)

    changed = fn operation, vars ->
      if operation =~ "query SymphonyOwnerDecisionIssue" and
           Orchestrator.snapshot(context.server, 1_000).operator.holds[context.item.id] != nil do
        Agent.update(context.fixture, &put_in(&1.issue["updatedAt"], "human-edit-before-write"))
      end

      query.(operation, vars)
    end

    assert {:ok, %{status: :conflict, reason: :checkpoint_changed, receipt: nil}} =
             OperatorDecision.submit(context.item, "1", :browser, Keyword.put(context.opts, :query, changed))

    assert Agent.get(context.fixture, &mutations/1) == []
  end

  test "failed verification after a durable queue intent leaves the issue in Backlog", context do
    item = %{context.item | host_receipt_required: true}
    counter = :counters.new(1, [])

    verification = fn _item ->
      :counters.add(counter, 1, 1)
      %{"status" => if(:counters.get(counter, 1) == 1, do: "passed", else: "stale")}
    end

    assert {:ok, %{receipt: %{}, pending_step: :queue, reason: :host_verification_required}} =
             OperatorDecision.submit(item, "1", :browser, Keyword.put(context.opts, :verification, verification))

    assert Agent.get(context.fixture, & &1.issue["state"]["name"]) == "Backlog"
    refute "SymphonyOwnerDecisionQueue" in Agent.get(context.fixture, &mutations/1)
  end

  test "a provider outage after journaling and before the first write retains an unconfirmed operation", context do
    query = Keyword.fetch!(context.opts, :query)

    unavailable = fn operation, vars ->
      if Orchestrator.snapshot(context.server, 1_000).operator.holds[context.item.id] != nil,
        do: {:error, :timeout},
        else: query.(operation, vars)
    end

    assert {:ok, %{status: :unconfirmed, reason: :answer_receipt_unavailable, pending_step: :receipt}} =
             OperatorDecision.submit(context.item, "1", :browser, Keyword.put(context.opts, :query, unavailable))

    assert Agent.get(context.fixture, &mutations/1) == []
  end

  test "a competing channel sees the same journal and immutable first answer", context do
    parent = self()
    query = Keyword.fetch!(context.opts, :query)

    slow_query = fn operation, variables ->
      if operation =~ "mutation SymphonyOwnerDecisionRecord" do
        send(parent, {:journal_ready, self()})

        receive do
          :record -> :ok
        end
      end

      query.(operation, variables)
    end

    winner = Task.async(fn -> OperatorDecision.submit(context.item, "2", :browser, Keyword.put(context.opts, :query, slow_query)) end)
    assert_receive {:journal_ready, writer}
    assert {:ok, %{operation_id: id, status: :unconfirmed}} = OperatorDecision.submit(context.item, "1", :telegram, context.opts)
    send(writer, :record)
    assert {:ok, %{operation_id: ^id, receipt: receipt}} = Task.await(winner)
    assert %{answer: "2", source: "browser"} = receipt
    assert {:ok, %{operation_id: ^id, receipt: ^receipt}} = OperatorDecision.submit(context.item, "1", :telegram, context.opts)
    assert Enum.count(Agent.get(context.fixture, &mutations/1), &(&1 == "SymphonyOwnerDecisionRecord")) == 1
  end

  test "a concurrent reservation before journaling leaves the provider untouched", context do
    assert {:ok, token} = Orchestrator.decision_reservation(context.server, :acquire, context.item.id)
    assert {:error, :decision_busy} = OperatorDecision.submit(context.item, "1", :browser, context.opts)
    assert Agent.get(context.fixture, & &1.log) == []
    assert :ok = Orchestrator.decision_reservation(context.server, :release, context.item.id, token)
  end

  test "a pre-journal Telegram receipt survives a different browser selection", context do
    fail(context, "SymphonyOwnerDecisionResolve", :error)
    assert {:ok, %{receipt: receipt}} = OperatorDecision.submit(context.item, "1", :telegram, context.opts)
    assert %{source: "telegram", answer: "1"} = receipt
    assert {:ok, persisted} = OperatorState.load(context.path)
    stop_supervised!(Orchestrator)
    assert :ok = OperatorState.save(context.path, Map.delete(persisted, :decision_operations))
    start_scheduler(context.server, context.path, &fixture_scope/0)
    fail(context, "SymphonyOwnerDecisionResolve", nil)
    current = OperatorBoard.work_item(Agent.get(context.fixture, & &1.issue))

    assert {:ok, %{status: :queued, receipt: ^receipt}} = OperatorDecision.submit(current, "2", :browser, context.opts)
    assert Enum.count(Agent.get(context.fixture, &mutations/1), &(&1 == "SymphonyOwnerDecisionRecord")) == 1
  end

  test "a pre-journal resolved Workpad verifies all prior effects without a rewrite", context do
    assert {:ok, %{receipt: receipt, status: :queued}} = OperatorDecision.submit(context.item, "1", :telegram, context.opts)
    assert {:ok, persisted} = OperatorState.load(context.path)
    assert :ok = OperatorState.save(context.path, Map.delete(persisted, :decision_operations))
    stop_supervised!(Orchestrator)
    start_scheduler(context.server, context.path, &fixture_scope/0)
    revision = Agent.get(context.fixture, & &1.issue["updatedAt"])

    assert {:ok, %{status: :queued, receipt: ^receipt}} =
             OperatorDecision.submit(%{context.item | revision: revision}, "2", :browser, context.opts)

    assert length(Agent.get(context.fixture, &mutations/1)) == 3
  end

  test "resolving a Workpad preserves unrelated comments and relations", context do
    prior = Agent.get(context.fixture, & &1.issue)
    existing_comment = %{"id" => "someone-else", "body" => "A separate discussion", "updatedAt" => prior["updatedAt"]}
    Agent.update(context.fixture, &update_in(&1.issue["comments"]["nodes"], fn notes -> [existing_comment | notes] end))
    Agent.update(context.fixture, &put_in(&1.issue["inverseRelations"]["nodes"], [%{"type" => "relatesTo"}]))
    assert {:ok, :queued} = choose(context, "1")
    assert existing_comment in Agent.get(context.fixture, & &1.issue["comments"]["nodes"])
  end

  test "unknown dependency metadata cannot authorize Todo", context do
    Agent.update(context.fixture, &put_in(&1.issue["inverseRelations"]["nodes"], [%{"issue" => %{"id" => "unknown"}}]))
    assert {:ok, :recorded, :dependencies_pending} = choose(context, "1")
  end

  test "a queue health failure preserves the accepted reply and leaves Todo untouched", context do
    runtime = fn -> %{operator: %{error: :health_unknown, holds: %{}}, running: [], retrying: []} end
    assert {:ok, :recorded, :operator_state_unavailable} = choose(context, "1", runtime: runtime)
    assert Agent.get(context.fixture, & &1.issue["state"]["name"]) == "Backlog"
  end

  test "an incomplete or foreign receipt object cannot capture a decision", context do
    query = Keyword.fetch!(context.opts, :query)

    malformed = fn operation, variables ->
      if operation =~ "query SymphonyOwnerDecisionReceipt",
        do: ok("comments", %{"nodes" => [nil], "pageInfo" => %{"hasNextPage" => false}}),
        else: query.(operation, variables)
    end

    assert {:error, :answer_receipt_conflict} = choose(context, "1", query: malformed)
    assert {:ok, :queued} = choose(context, "1")
    Agent.update(context.fixture, &update_in(&1.receipt["body"], fn body -> String.replace(body, ~s("project":"project"), ~s("project":"foreign")) end))
    assert {:error, :answer_receipt_conflict} = choose(context, "1")
  end

  test "a failed provider read keeps the same journal but does not confirm an answer", context do
    fail(context, "SymphonyOwnerDecisionRecord", :timeout_without_receipt_verification)

    assert {:ok, %{status: :unconfirmed, pending_step: :receipt, receipt: nil, operation_id: id}} =
             OperatorDecision.submit(context.item, "1", :telegram, context.opts)

    assert {:ok, %{status: :unconfirmed, receipt: nil}} = OperatorDecision.operation(id, context.opts)
    fail(context, "SymphonyOwnerDecisionReceipt", nil)
    assert {:ok, %{status: :queued, receipt: %{source: "telegram", answer: "1"}}} = OperatorDecision.reconcile(id, context.opts)
    assert Enum.count(Agent.get(context.fixture, &mutations/1), &(&1 == "SymphonyOwnerDecisionRecord")) == 1
  end

  test "a malformed private journal fails closed before restoring dispatch", context do
    fail(context, "SymphonyOwnerDecisionQueue", :error)
    assert {:ok, %{operation_id: id, pending_step: :queue}} = OperatorDecision.submit(context.item, "1", :telegram, context.opts)
    assert {:ok, saved} = OperatorState.load(context.path)
    journal = saved.decision_operations
    original = journal[id]

    for corrupt <- [
          false,
          Map.put(original, "intent", false),
          Map.put(original, "completed", false),
          Map.put(original, "completed", ["receipt", "workpad"]),
          Map.put(original, "confirmed", false),
          Map.put(original, "receipt", false),
          Map.put(original["receipt"], "decision", false) |> then(&Map.put(original, "receipt", &1)),
          Map.put(original, "pending", false),
          put_in(original["pending"]["after"]["state"]["name"], "Backlog")
        ] do
      assert :ok = OperatorState.save(context.path, %{saved | decision_operations: Map.put(journal, id, corrupt)})
      assert {:error, :invalid_operator_state} = OperatorState.load(context.path)
    end

    assert :ok = OperatorState.save(context.path, %{saved | decision_operations: false})
    assert {:error, :invalid_operator_state} = OperatorState.load(context.path)
  end

  test "a pending Todo state must agree with the provider's current team mapping", context do
    fail(context, "SymphonyOwnerDecisionQueue", :error)
    assert {:ok, %{operation_id: id, pending_step: :queue}} = OperatorDecision.submit(context.item, "1", :browser, context.opts)
    assert {:ok, saved} = OperatorState.load(context.path)
    stop_supervised!(Orchestrator)
    stale = put_in(saved.decision_operations[id]["pending"]["after"]["state"]["id"], "not-the-todo-state")
    assert :ok = OperatorState.save(context.path, stale)
    start_scheduler(context.server, context.path, &fixture_scope/0)
    fail(context, "SymphonyOwnerDecisionQueue", nil)
    assert {:ok, %{status: :conflict, reason: :checkpoint_changed}} = OperatorDecision.reconcile(id, context.opts)
    assert Enum.count(Agent.get(context.fixture, &mutations/1), &(&1 == "SymphonyOwnerDecisionQueue")) == 1
    assert Agent.get(context.fixture, & &1.issue["state"]["name"]) == "Backlog"
  end

  test "restored progress without the original Workpad proof cannot authorize a related write", context do
    fail(context, "SymphonyOwnerDecisionQueue", :error)
    assert {:ok, %{operation_id: id, receipt: receipt}} = OperatorDecision.submit(context.item, "1", :browser, context.opts)
    assert {:ok, saved} = OperatorState.load(context.path)
    initial = saved.decision_operations[id]
    body = "## Symphony Workpad\nStage: Changed by another operator"
    Agent.update(context.fixture, &update_in(&1.issue, fn issue -> put_workpad(issue, body, "later") end))
    observations = %{initial["confirmed"] | "workpad_digest" => OperatorScope.digest(body), "workpad_revision" => "later"}
    original_writes = Agent.get(context.fixture, &mutations/1)

    for completed <- [["receipt"], ["receipt", "labels"], ["receipt", "labels", "workpad"]] do
      progress = %{initial | "pending" => nil, "completed" => completed, "confirmed" => observations, "reason" => "future_status"}
      :sys.replace_state(context.scheduler, fn state -> put_in(state.operator.decision_operations[id], progress) end)

      assert {:ok, %{reason: :decision_status_unconfirmed}} = OperatorDecision.operation(id, context.opts)
      assert {:ok, %{reason: :workpad_changed, receipt: ^receipt}} = OperatorDecision.reconcile(id, context.opts)
      assert Agent.get(context.fixture, &mutations/1) == original_writes
    end
  end

  test "an unconfirmed receipt cannot have a confirmed provider image in private state", context do
    fail(context, "SymphonyOwnerDecisionRecord", :error)
    assert {:ok, %{operation_id: id, pending_step: :receipt}} = OperatorDecision.submit(context.item, "1", :telegram, context.opts)
    assert {:ok, saved} = OperatorState.load(context.path)
    broken = put_in(saved.decision_operations[id]["confirmed"], false)
    assert :ok = OperatorState.save(context.path, broken)
    assert {:error, :invalid_operator_state} = OperatorState.load(context.path)
  end

  test "a state writer trims settled replies under pressure and preserves unfinished Workpad and native requests", context do
    fail(context, "SymphonyOwnerDecisionResolve", :error)
    assert {:ok, %{operation_id: id, receipt: receipt}} = OperatorDecision.submit(context.item, "1", :browser, context.opts)
    initial = :sys.get_state(context.scheduler).operator
    text = String.duplicate("ü", 4_000)

    crowded = Enum.reduce(1..270, initial, &retain_closed_request(&2, "retired-#{&1}", text))
    {crowded, live, _binding} = open_request(crowded, "live-written")
    assert byte_size(Jason.encode!(crowded)) > 2_097_152
    :sys.replace_state(context.scheduler, &%{&1 | operator: crowded})

    assert {:ok, _} = Orchestrator.operator_control(context.server, :instruction, %{"id" => "unrelated", "text" => "Continue the unrelated work."})
    assert {:ok, recovered} = OperatorState.load(context.path)
    assert map_size(recovered.owner_requests) in 20..65
    assert recovered.owner_requests["retired-270"]["phase"] == "acknowledged"
    refute Map.has_key?(recovered.owner_requests, "retired-1")
    assert recovered.holds["live-written"]["hold_id"] == live["hold_id"]
    assert OperatorRequest.dispatchable?(recovered, "unrelated")
    assert {:ok, %{pending_step: :workpad, receipt: ^receipt}} = OperatorDecision.operation(id, context.opts)
    assert {:ok, _} = Orchestrator.operator_control(context.server, :continue_intake)
    refute Orchestrator.snapshot(context.server, 1_000).operator.paused

    fail(context, "SymphonyOwnerDecisionResolve", nil)
    assert {:ok, %{status: :queued, receipt: ^receipt}} = OperatorDecision.reconcile(id, context.opts)
  end

  test "terminal conflicts without receipts cannot fill storage or displace an uncertain write", context do
    fail(context, "SymphonyOwnerDecisionRecord", :error)

    assert {:ok, %{operation_id: pending_id, status: :unconfirmed, receipt: nil}} =
             OperatorDecision.submit(context.item, "1", :browser, context.opts)

    evidence = String.duplicate("\n- Verified fixture evidence for this part of the task.", 460)
    query = Keyword.fetch!(context.opts, :query)

    racing_query = fn operation, vars ->
      if operation =~ "query SymphonyOwnerDecisionIssue" and
           Map.has_key?(Orchestrator.snapshot(context.server, 1_000).operator.holds, vars["id"]) do
        Agent.update(context.fixture, &put_in(&1.issue["updatedAt"], "concurrent-edit"))
      end

      query.(operation, vars)
    end

    conflict_ids =
      for number <- 1..96 do
        issue = raw_issue() |> Map.put("id", "raced-#{number}") |> put_workpad(context.item.workpad <> evidence, context.item.workpad_updated_at)
        Agent.update(context.fixture, &%{&1 | issue: issue, receipt: nil})
        item = OperatorBoard.work_item(issue)

        assert {:ok, %{operation_id: id, status: :conflict, pending_step: nil, receipt: nil}} =
                 OperatorDecision.submit(item, "2", :browser, Keyword.put(context.opts, :query, racing_query))

        id
      end

    assert byte_size(evidence) * length(conflict_ids) > 2_097_152
    assert {:ok, _} = Orchestrator.operator_control(context.server, :continue_intake)
    assert {:ok, saved} = OperatorState.load(context.path)
    assert map_size(saved.decision_operations) < 24
    assert {:error, :decision_operation_not_found} = OperatorDecision.operation(hd(conflict_ids), context.opts)
    assert {:ok, %{status: :conflict}} = OperatorDecision.operation(List.last(conflict_ids), context.opts)
    assert {:ok, %{status: :unconfirmed, pending_step: :receipt, receipt: nil}} = OperatorDecision.operation(pending_id, context.opts)
    assert Orchestrator.snapshot(context.server, 1_000).operator.holds[context.item.id]["decision_operation_id"] == pending_id
  end

  test "the real provider adapter reads through the configured tracker and redacts error bodies", context do
    previous = Req.default_options()
    on_exit(fn -> Req.default_options(previous) end)
    provider = Keyword.fetch!(context.opts, :query)
    opts = Keyword.delete(context.opts, :query)

    Req.default_options(
      Keyword.put(previous, :plug, fn conn ->
        assert conn.host == "api.linear.app"
        assert Plug.Conn.get_req_header(conn, "authorization") == ["token"]
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        %{"query" => query, "variables" => vars} = Jason.decode!(body)
        {:ok, result} = provider.(query, vars)
        Req.Test.json(conn, result)
      end)
    )

    assert {:ok, %{status: :queued}} = OperatorDecision.submit(context.item, "1", :browser, opts)

    Req.default_options(Keyword.put(previous, :plug, fn conn -> Plug.Conn.send_resp(conn, 500, "private answer marker") end))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{reason: :answer_receipt_unavailable, receipt: %{answer: "1"}}} =
                 OperatorDecision.submit(context.item, "2", :telegram, opts)
      end)

    refute log =~ "private answer marker"

    Req.default_options(Keyword.put(previous, :plug, &Req.Test.transport_error(&1, :closed)))

    assert {:ok, %{reason: :answer_receipt_unavailable, receipt: %{answer: "1"}}} =
             OperatorDecision.submit(context.item, "2", :telegram, opts)
  end

  test "a changed Workpad after resolution prevents the status write", context do
    Agent.update(context.fixture, &%{&1 | after_resolve: fn issue -> put_workpad(issue, "## Symphony Workpad\nStage: New scope", "later") end})
    assert {:ok, :recorded, :workpad_changed} = choose(context, "1")
    refute "SymphonyOwnerDecisionQueue" in mutations(Agent.get(context.fixture, & &1))
  end

  test "receipt from another issue or edited content cannot authorize writes", context do
    fail(context, "SymphonyOwnerDecisionResolve", :error)
    assert {:ok, :recorded, _} = choose(context, "1")
    Agent.update(context.fixture, &%{&1 | receipt: put_in(&1.receipt, ["issue", "id"], "other")})
    assert {:error, :answer_receipt_conflict} = choose(context, "1")

    Agent.update(context.fixture, fn state ->
      receipt = put_in(state.receipt, ["issue", "id"], context.item.id)
      %{state | receipt: Map.update!(receipt, "body", &String.replace(&1, "## Owner answer", "## Changed answer"))}
    end)

    assert {:error, :answer_receipt_conflict} = choose(context, "1")
    assert length(mutations(Agent.get(context.fixture, & &1))) == 2
  end

  test "reservation excludes duplicate owners, cannot be stolen, and is cleared on owner death", context do
    parent = self()

    owner =
      spawn(fn ->
        {:ok, token} = Orchestrator.decision_reservation(context.server, :acquire, context.item.id)
        send(parent, {:reserved, token})

        receive do
          :finish -> :ok
        end
      end)

    assert_receive {:reserved, token}
    assert {:error, :decision_busy} = Orchestrator.decision_reservation(context.server, :acquire, context.item.id)
    assert {:error, :decision_reservation_lost} = Orchestrator.decision_reservation(context.server, :release, context.item.id, token)
    monitor = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}
    assert_lease_released(context.server, context.item.id)
  end

  test "authority restart kills the owned decision task and invalidates its old token", %{root: root} do
    scheduler = __MODULE__.RestartScheduler
    tasks = __MODULE__.RestartTasks
    runtime = __MODULE__.RestartRuntime
    runtime_opts = [name: runtime, orchestrator_name: scheduler, task_supervisor_name: tasks]
    start_supervised!({AgentRuntimeSupervisor, runtime_opts})
    parent = self()

    {:ok, owner} =
      Task.Supervisor.start_child(tasks, fn ->
        {:ok, token} = Orchestrator.decision_reservation(scheduler, :acquire, "target")
        send(parent, {:owned, token})

        receive do
          :finish -> :ok
        end
      end)

    assert_receive {:owned, token}
    monitor = Process.monitor(owner)
    previous = Process.whereis(scheduler)
    Process.exit(previous, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, _}, 2_000
    assert_restarted(scheduler, previous)
    assert {:error, :decision_reservation_lost} = Orchestrator.decision_reservation(scheduler, :validate, "target", token)
    assert File.dir?(root)
  end

  test "a lost provider call releases the reservation and leaves the decision unanswered", context do
    assert {:error, :decision_service_unavailable} = choose(context, "1", query: fn _, _ -> exit(:provider_down) end)
    assert :sys.get_state(context.scheduler).decision_leases == %{}
    assert Agent.get(context.fixture, & &1.receipt) == nil
  end

  test "a receipt naming a nonexistent option cannot authorize a retry", context do
    assert {:ok, :queued} = choose(context, "1")
    previous = mutations(Agent.get(context.fixture, & &1))
    Agent.update(context.fixture, &update_in(&1.receipt["body"], fn body -> String.replace(body, ~s("answer":"1"), ~s("answer":"missing")) end))
    assert {:error, :answer_receipt_conflict} = choose(context, "1")
    assert mutations(Agent.get(context.fixture, & &1)) == previous
  end

  test "a concurrent issue move during label removal preserves the workpad", context do
    Agent.update(context.fixture, &put_in(&1.issue["labels"]["nodes"], [%{"id" => "decision", "name" => "needs-decision"}]))
    read = Keyword.fetch!(context.opts, :query)

    query = fn operation, variables ->
      result = read.(operation, variables)

      if operation =~ "mutation SymphonyOwnerDecisionLabels" do
        Agent.update(context.fixture, &put_in(&1.issue["state"], %{"id" => "todo", "name" => "Todo", "type" => "unstarted"}))
      end

      result
    end

    assert {:ok, :recorded, :issue_state_changed} = choose(context, "1", query: query)
    state = Agent.get(context.fixture, & &1)
    assert hd(state.issue["comments"]["nodes"])["body"] == context.item.workpad
    assert mutations(state) == ["SymphonyOwnerDecisionRecord", "SymphonyOwnerDecisionLabels"]
  end

  test "an unknown blocker remains held and changes to routing invalidate the original operation", context do
    Agent.update(context.fixture, &put_in(&1.issue["inverseRelations"]["nodes"], [%{"type" => "blocks"}]))
    assert {:ok, :recorded, :dependencies_pending} = choose(context, "1")
    Agent.update(context.fixture, &put_in(&1.issue["inverseRelations"]["nodes"], [%{"issue" => %{"id" => "unknown"}}]))
    assert {:ok, :recorded, :checkpoint_changed} = choose(context, "1")
    assert Agent.get(context.fixture, & &1.issue["state"]["name"]) == "Backlog"
  end

  test "an unrelated relation does not mask a missing Todo state", context do
    Agent.update(context.fixture, fn state ->
      state
      |> put_in([:issue, "inverseRelations", "nodes"], [%{"type" => "relatesTo"}])
      |> put_in([:issue, "team", "states", "nodes"], [%{"id" => "backlog", "name" => "Backlog"}])
    end)

    assert {:ok, :recorded, :todo_state_unavailable} = choose(context, "1")
    state = Agent.get(context.fixture, & &1)
    assert state.issue["state"]["name"] == "Backlog"
    assert mutations(state) == ["SymphonyOwnerDecisionRecord", "SymphonyOwnerDecisionResolve"]
  end

  defp fixture_scope, do: {:ok, %{id: String.duplicate("1", 64), tracker_project: "project"}}

  defp start_scheduler(server, path, scope),
    do: start_supervised!({Orchestrator, name: server, operator_state_path: path, operator_scope_fun: scope})

  defp use_raw_workflow(path, root, project) do
    Workflow.set_workflow_file_path(path)

    write_workflow_file!(path,
      workspace_root: root,
      tracker_project_slug: project,
      tracker_endpoint: "http://127.0.0.1:27181/graphql",
      codex_command: "/usr/bin/false",
      poll_interval_ms: 600_000
    )
  end

  defp restore_linear_client({:ok, client}), do: Application.put_env(:symphony_elixir, :linear_client_module, client)
  defp restore_linear_client(:error), do: Application.delete_env(:symphony_elixir, :linear_client_module)

  defp assert_foreign_decision_hidden(context, opts, id, old_scope) do
    refute Map.has_key?(Orchestrator.snapshot(context.server, 1_000).operator.holds, context.item.id)
    assert {:ok, []} = OperatorDecision.operations(opts)
    assert {:error, :decision_operation_not_found} = OperatorDecision.operation(id, opts)
    assert {:error, :decision_operation_not_found} = OperatorDecision.reconcile(id, opts)
    assert {:error, :decision_operation_not_found} = Orchestrator.operator_control(context.server, :decision_operation_get, %{"id" => id, "scope" => old_scope})
    assert {:ok, []} = Orchestrator.operator_control(context.server, :decision_operation_list, %{"scope" => old_scope})
  end

  defp assert_issue_admitted(server, id, retries \\ 40)
  defp assert_issue_admitted(_server, _id, 0), do: flunk("The moved issue did not dispatch")

  defp assert_issue_admitted(server, id, retries) do
    runtime = Orchestrator.snapshot(server, 1_000)

    unless Enum.any?(runtime.running ++ runtime.retrying, &(&1.issue_id == id)) do
      Process.sleep(10)
      assert_issue_admitted(server, id, retries - 1)
    end
  end

  defp choose(context, option, extra \\ []), do: OperatorDecision.choose(context.item, option, Keyword.merge(context.opts, extra))
  defp fail(context, operation, value), do: Agent.update(context.fixture, &%{&1 | fail: Map.put(&1.fail, operation, value)})

  defp open_request(operator, id) do
    binding = %{
      "project_id" => "fixture",
      "issue_id" => id,
      "identifier" => id,
      "workspace" => "/fixture",
      "workflow_id" => "workflow",
      "definition_id" => "definition",
      "attempt_id" => id,
      "port_id" => "port",
      "thread_id" => "root",
      "turn_id" => "turn"
    }

    question = %{"kind" => "written", "occurrence_id" => "occurrence", "question" => "What should the next run do?"}
    call = %{"call_id" => "item", "rpc_id" => 12, "turn_id" => "turn"}
    {:ok, operator, request} = OperatorRequest.open(operator, binding, question, call)
    {operator, request, binding}
  end

  defp retain_closed_request(operator, id, text) do
    {operator, request, binding} = open_request(operator, id)
    params = %{"address" => OperatorRequest.view(operator)[id].address, "answer" => text}
    {:ok, operator, %{"receipt" => receipt}} = OperatorRequest.submit(operator, params, :browser)
    {:ok, operator, _} = OperatorRequest.ack(operator, binding, request["handle"], receipt["id"])
    operator
  end

  defp respond(state, query, vars) do
    [_, operation] = Regex.run(~r/(?:query|mutation)\s+(\w+)/, query)
    state = %{state | log: state.log ++ [{operation, vars}]}
    failure = state.fail[operation]

    if failure == :error do
      {{:error, :timeout}, state}
    else
      {result, state} = perform(state, operation, vars)

      case failure do
        :timeout_after_saved -> {{:error, :timeout}, put_in(state.fail["SymphonyOwnerDecisionIssue"], :error)}
        :timeout_without_receipt_verification -> {{:error, :timeout}, put_in(state.fail["SymphonyOwnerDecisionReceipt"], :error)}
        _ -> {response_failure(result, failure), state}
      end
    end
  end

  defp response_failure(_result, :timeout_written), do: {:error, :timeout}
  defp response_failure({:ok, body}, :partial_error), do: {:ok, Map.put(body, "errors", [%{"message" => "partial"}])}
  defp response_failure(result, _failure), do: result

  defp perform(state, "SymphonyOwnerDecisionIssue", _vars), do: {ok("issue", state.issue), state}

  defp perform(state, "SymphonyOwnerDecisionReceipt", %{"id" => id}) do
    nodes = if state.receipt && state.receipt["id"] == id, do: [state.receipt], else: []
    {ok("comments", %{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => false}}), state}
  end

  defp perform(state, "SymphonyOwnerDecisionRecord", vars) do
    receipt = %{"id" => vars["id"], "body" => vars["body"], "issue" => %{"id" => vars["issue"]}}
    issue = Map.put(state.issue, "updatedAt", "receipt-added")
    issue = if state.after_record, do: state.after_record.(issue), else: issue
    {ok("commentCreate", %{"success" => true}), %{state | receipt: receipt, issue: issue}}
  end

  defp perform(state, "SymphonyOwnerDecisionResolve", vars) do
    issue = put_workpad(state.issue, vars["body"], "2026-11-08T23:00:00Z")
    issue = if state.after_resolve, do: state.after_resolve.(issue), else: issue
    {ok("commentUpdate", %{"success" => true}), %{state | issue: issue}}
  end

  defp perform(state, "SymphonyOwnerDecisionQueue", _vars) do
    issue = state.issue |> Map.put("state", %{"id" => "todo", "name" => "Todo", "type" => "unstarted"}) |> Map.put("updatedAt", "todo-set")
    {ok("issueUpdate", %{"success" => true}), %{state | issue: issue}}
  end

  defp perform(state, "SymphonyOwnerDecisionLabels", vars) do
    issue = update_in(state.issue, ["labels", "nodes"], &Enum.filter(&1, fn label -> label["id"] in vars["labels"] end)) |> Map.put("updatedAt", "labels-set")
    {ok("issueUpdate", %{"success" => true}), %{state | issue: issue}}
  end

  defp ok(key, value), do: {:ok, %{"data" => %{key => value}}}
  defp mutations(state), do: state.log |> Enum.map(&elem(&1, 0)) |> Enum.reject(&(&1 in ["SymphonyOwnerDecisionIssue", "SymphonyOwnerDecisionReceipt"]))

  defp put_workpad(issue, body, updated) do
    update_in(issue["comments"]["nodes"], fn notes ->
      Enum.map(notes, fn
        %{"id" => "workpad-one"} = note -> %{note | "body" => body, "updatedAt" => updated}
        note -> note
      end)
    end)
  end

  defp raw_issue do
    %{
      "id" => "issue-one",
      "identifier" => "DEMO-179",
      "title" => "Create an account",
      "url" => "https://linear.app/fixtures/issue/DEMO-179",
      "updatedAt" => "2026-11-08T21:00:00Z",
      "archivedAt" => nil,
      "project" => %{"slugId" => "project"},
      "state" => %{"id" => "backlog", "name" => "Backlog", "type" => "backlog"},
      "team" => %{"states" => %{"nodes" => [%{"id" => "todo", "name" => "Todo"}]}},
      "labels" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}},
      "inverseRelations" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}},
      "comments" => %{"nodes" => [%{"id" => "workpad-one", "body" => workpad(decision()), "updatedAt" => "2026-11-08T21:00:00Z"}], "pageInfo" => %{"hasNextPage" => false}}
    }
  end

  defp workpad(value), do: "## Symphony Workpad\n\nStage: Owner decision required\nDecision status: waiting for owner\n\n```symphony-decision\n#{Jason.encode!(value)}\n```"

  defp decision do
    %{
      "id" => "registration-policy",
      "question" => "Who may create a demo account?",
      "recommended" => "1",
      "options" => [
        %{"id" => "1", "label" => "Open registration", "description" => "Anyone can create an account."},
        %{"id" => "2", "label" => "Manual review", "description" => "An owner approves each workspace."}
      ]
    }
  end

  defp assert_lease_released(server, id, attempts \\ 20)
  defp assert_lease_released(_server, _id, 0), do: flunk("Reservation was not released")

  defp assert_lease_released(server, id, attempts) do
    case Orchestrator.decision_reservation(server, :acquire, id) do
      {:ok, token} ->
        assert :ok = Orchestrator.decision_reservation(server, :release, id, token)

      {:error, :decision_busy} ->
        Process.sleep(10)
        assert_lease_released(server, id, attempts - 1)
    end
  end

  defp assert_restarted(server, previous, attempts \\ 20)
  defp assert_restarted(_server, _previous, 0), do: flunk("Authority did not restart")

  defp assert_restarted(server, previous, attempts) do
    if Process.whereis(server) in [nil, previous] do
      Process.sleep(10)
      assert_restarted(server, previous, attempts - 1)
    else
      assert is_map(Orchestrator.snapshot(server, 1_000))
    end
  end
end
