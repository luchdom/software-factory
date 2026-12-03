defmodule SymphonyElixir.OrchestratorOwnerWaitTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{OperatorRequest, OperatorState, WorkflowReporting}

  @tag :tmp_dir
  test "worker DOWN restores the issue-local wait before any intake or retry, including after restart", %{tmp_dir: root} do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory", workspace_root: root, codex_command: "true")
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [])

    issue = %Issue{id: "issue-uuid", identifier: "ENG-42", title: "Sample task", state: "Todo", dispatchable: true}
    path = Path.join(root, "operator.json")
    server = __MODULE__.Runtime
    pid = start_supervised!({Orchestrator, name: server, operator_state_path: path})
    worker = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> if Process.alive?(worker), do: Process.exit(worker, :kill) end)

    binding = %{
      "project_id" => "example",
      "issue_id" => issue.id,
      "identifier" => issue.identifier,
      "workspace" => Path.join(root, "worktree"),
      "workflow_id" => "workflow",
      "definition_id" => "definition",
      "attempt_id" => "source-attempt",
      "thread_id" => "source-thread",
      "port_id" => "source-port",
      "turn_id" => "source-turn"
    }

    question = %{"kind" => "written", "question" => "Which rule should apply?", "occurrence_id" => "audit-entry"}
    call = %{"call_id" => "owner-call", "rpc_id" => 4, "turn_id" => "source-turn"}
    assert {:ok, operator, _} = OperatorRequest.open(OperatorState.default(), binding, question, call)

    old_view = OperatorRequest.view(operator)[issue.id]
    assert {:ok, operator, _} = OperatorRequest.submit(operator, %{"address" => old_view.address, "answer" => "Include backorders"}, :browser)
    assert :ok = OperatorState.save(path, operator)

    :sys.replace_state(pid, fn state ->
      entry = %{
        attempt_id: binding["attempt_id"],
        binding: binding,
        ref: Process.monitor(worker),
        pid: worker,
        issue: issue,
        identifier: issue.identifier,
        started_at: DateTime.utc_now(),
        session_id: nil
      }

      %{state | operator: operator, hold_for_review: true, running: %{issue.id => entry}, claimed: MapSet.new([issue.id])}
    end)

    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
    Process.exit(worker, :kill)
    await_worker_held(server, issue.id, 50)
    assert :ok = Orchestrator.request_refresh(server) |> refresh_requested()
    assert %{operator: %{paused: false}, running: [], retrying: []} = Orchestrator.snapshot(server, 1_000)

    %{"hold_id" => held_id} = assert_owner_hold(path, issue.id)
    assert held_id != old_view.hold_id
    issue_id = issue.id
    assert {:ok, %{requests: %{^issue_id => _}}} = Orchestrator.operator_control(server, :request_list)

    stop_supervised!(Orchestrator)
    restarted = start_supervised!({Orchestrator, name: server, operator_state_path: path})
    assert %{operator: %{paused: false}, running: [], retrying: []} = Orchestrator.snapshot(server, 1_000)
    assert %{"hold_id" => ^held_id} = assert_owner_hold(path, issue.id)

    state = :sys.get_state(restarted)
    refute Orchestrator.should_dispatch_issue_for_test(issue, state)
    independent = %{issue | id: "independent-uuid", identifier: "ENG-43"}
    assert Orchestrator.should_dispatch_issue_for_test(independent, state)

    workspace = Path.join(root, issue.identifier)
    File.mkdir_p!(workspace)
    retained = Path.join(workspace, "saved-before-reply.txt")
    File.write!(retained, "Retained workspace evidence")
    stop_supervised!(Orchestrator)
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [%{issue | state: "Done"}])
    start_supervised!({Orchestrator, name: server, operator_state_path: path})

    assert %{operator: %{paused: false}, running: [], retrying: []} = Orchestrator.snapshot(server, 1_000)
    assert File.read!(retained) == "Retained workspace evidence"
    assert %{"hold_id" => ^held_id} = assert_owner_hold(path, issue.id)
  end

  @tag :tmp_dir
  test "a replaced attempt rejects retired updates, ports, turns, and another project", %{tmp_dir: root} do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory", workspace_root: root, codex_command: "true")

    issue = %Issue{id: "issue-uuid", identifier: "ENG-42", title: "Sample task", state: "Todo", dispatchable: true}
    path = Path.join(root, "operator.json")
    assert :ok = OperatorState.save(path, %{OperatorState.default() | paused: true})
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
    server = __MODULE__.Runtime
    runtime = start_supervised!({Orchestrator, name: server, operator_state_path: path})

    workspace = Path.join(root, "worktree")
    delivery = %{"issue_id" => issue.id, "identifier" => issue.identifier, "workspace" => workspace, "workflow_id" => "workflow"}
    binding = Map.merge(delivery, %{"project_id" => "project-a", "attempt_id" => "replacement", "definition_id" => "frozen"})
    definition = %{version: 1, stages: [%{id: "audit", label: "Audit", team: []}], roles: []}
    worker = self()
    app_port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])
    old_worker = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> if Process.alive?(old_worker), do: Process.exit(old_worker, :kill) end)

    :sys.replace_state(runtime, fn state ->
      Process.monitor(old_worker)

      entry = %{
        attempt_id: "replacement",
        binding: binding,
        definition: definition,
        workflow: nil,
        pid: worker,
        ref: make_ref(),
        issue: issue,
        identifier: issue.identifier,
        started_at: DateTime.utc_now(),
        session_id: nil,
        codex_app_server_pid: nil,
        codex_input_tokens: 0,
        codex_output_tokens: 0,
        codex_total_tokens: 0,
        last_codex_timestamp: nil,
        last_codex_message: nil,
        last_codex_event: nil
      }

      %{state | running: %{issue.id => entry}}
    end)

    root_event = fn project ->
      context = %{"project" => %{"id" => project}, "delivery" => delivery}
      {:root, context, workspace, "new-port", "root-thread", true, true, app_port}
    end

    assert {:error, :invalid_root_binding} = Orchestrator.observe(runtime, issue.id, "replacement", root_event.("project-b"))
    assert {:ok, nil} = Orchestrator.observe(runtime, issue.id, "replacement", root_event.("project-a"))
    assert :ok = Orchestrator.observe(runtime, issue.id, "replacement", {:turn, "new-port", "root-thread", "new-turn"})
    assert {:error, :retired_turn} = Orchestrator.observe(runtime, issue.id, "replacement", {:turn, "new-port", "root-thread", "new-turn"})

    report = fn port, thread, turn ->
      deadline = System.monotonic_time(:millisecond) + 10_000
      {:report, port, thread, turn, %{"call_id" => "call"}, %{"type" => "stage_enter", "stage" => "audit"}, deadline}
    end

    valid_report = report.("new-port", "root-thread", "new-turn")
    assert {:error, :stale_attempt} = Orchestrator.observe(runtime, issue.id, "retired-attempt", valid_report)

    for scope <- [
          report.("old-port", "root-thread", "new-turn"),
          report.("new-port", "root-thread", "old-turn"),
          report.("new-port", "outside-thread", "new-turn")
        ] do
      assert {:error, :wrong_port_or_turn} = Orchestrator.observe(runtime, issue.id, "replacement", scope)
    end

    send(runtime, {:worker_runtime_info, issue.id, "retired-attempt", old_worker, %{workspace_path: "/tmp/older-worktree"}})

    send(
      runtime,
      {:codex_worker_update, issue.id, "retired-attempt", old_worker,
       %{
         event: :session_started,
         timestamp: DateTime.utc_now(),
         session_id: "old-session"
       }}
    )

    Process.exit(old_worker, :kill)
    assert {:ok, %{"occurrence_id" => occurrence}} = Orchestrator.observe(runtime, issue.id, "replacement", valid_report)
    assert WorkflowReporting.protocol_id?(occurrence)

    assert %{running: [run], retrying: []} = Orchestrator.snapshot(server, 1_000)
    assert %{attempt_id: "replacement", workflow: %{current_occurrence_id: ^occurrence}, session_id: nil} = run

    report = fn args, expire_after ->
      deadline = System.monotonic_time(:millisecond) + expire_after
      call = %{"call_id" => "queued", "rpc_id" => 23, "turn_id" => "new-turn"}
      {:report, "new-port", "root-thread", "new-turn", call, args, deadline}
    end

    finish = %{"type" => "stage_finish", "occurrence_id" => occurrence, "outcome" => "completed"}
    ask = %{"type" => "owner_ask", "occurrence_id" => occurrence, "kind" => "written", "question" => "Who decides?"}

    assert :ok = :sys.suspend(runtime)

    try do
      expired = Orchestrator.begin_observation(runtime, issue.id, "replacement", report.(ask, 100))
      accepted = Orchestrator.begin_observation(runtime, issue.id, "replacement", report.(finish, 15_000))
      operator = Task.async(fn -> Orchestrator.operator_control(server, :continue_intake) end)
      assert Task.yield(operator, 5_100) == nil
      assert :ok = :sys.resume(runtime)

      assert {:reply, {:error, :expired_coordinator_call}} = :gen_server.receive_response(expired, 1_000)

      assert {:reply, {:ok, %{"occurrence_id" => ^occurrence, "outcome" => "completed"}}} =
               :gen_server.receive_response(accepted, 1_000)

      assert {:ok, %{paused: false}} = Task.await(operator)
      assert {:ok, %{requests: %{}}} = Orchestrator.operator_control(server, :request_list)
    after
      :sys.resume(runtime)
    end

    Port.close(app_port)
    assert {:error, :expired_coordinator_call} = Orchestrator.observe(runtime, issue.id, "replacement", report.(finish, 1_000))
  end

  defp await_worker_held(server, id, attempts) when attempts > 0 do
    case Orchestrator.operator_control(server, :request_list) do
      {:ok, %{requests: %{^id => %{delivery: :held}}}} ->
        :ok

      _ ->
        Process.sleep(20)
        await_worker_held(server, id, attempts - 1)
    end
  end

  defp await_worker_held(_server, _id, 0), do: flunk("worker DOWN did not establish its recovery hold")

  defp refresh_requested({:ok, %{queued: true}}), do: :ok
  defp refresh_requested(%{queued: true}), do: :ok

  defp assert_owner_hold(path, id) do
    assert {:ok, operator} = OperatorState.load(path)
    assert %{status: :answer_saved, delivery: :held, receipt: %{answer: "Include backorders"}} = OperatorRequest.view(operator)[id]
    refute operator.paused
    assert %{"reason" => "awaiting_owner_reply"} = operator.holds[id]
    operator.holds[id]
  end
end
