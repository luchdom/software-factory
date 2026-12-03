defmodule SymphonyElixir.ProjectReviewHoldTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.OperatorState
  alias SymphonyElixir.Orchestrator.State

  @tag :tmp_dir
  test "review release matches the exact finished session and stores the note with it", %{tmp_dir: root} do
    path = Path.join(root, "operator.json")
    hold = %{"reason" => "awaiting_review", "identifier" => "ENG-42", "held_at" => "2026-11-18T00:00:00Z"}
    operator = %{OperatorState.default() | paused: true, holds: %{"issue-uuid" => hold}}
    assert :ok = OperatorState.save(path, operator)
    state = %State{operator: operator, operator_state_path: path, hold_for_review: true}

    release = fn request -> control(state, :release, request) end
    request = %{"id" => "issue-uuid", "reason" => "awaiting_review", "held_at" => hold["held_at"], "instruction" => "Exercise the new case."}

    assert {:reply, {:error, :stale_review}, ^state} = release.(Map.drop(request, ["held_at", "reason"]))
    assert {:reply, {:error, :stale_review}, ^state} = release.(%{request | "held_at" => "different-run"})
    assert {:reply, {:error, :invalid_instruction}, ^state} = release.(%{request | "instruction" => String.duplicate("a", 8_001)})
    assert {:ok, ^operator} = OperatorState.load(path)

    assert {:reply, {:ok, saved}, next} = release.(request)
    assert saved == next.operator
    assert saved.paused and saved.holds == %{}
    assert saved.instructions["issue-uuid"] == "Exercise the new case."
    assert {:ok, ^saved} = OperatorState.load(path)
    retried = control(next, :release, request)
    assert {:reply, {:error, :stale_review}, ^next} = retried
  end

  @tag :tmp_dir
  test "a lost completion write recovers the pre-dispatch hold and requires an explicit release", %{tmp_dir: root} do
    {issue, state} = profile_state(root)
    running = dispatch(issue, state)
    assert_receive {:started, {:ok, %{holds: holds_at_launch}}}
    recovery = holds_at_launch[issue.id]
    assert recovery["recovered"] and recovery["reason"] == "awaiting_review"
    assert running.operator.holds == %{}

    assert {:reply, {:ok, _}, paused} = control(running, :pause, %{})
    assert {:ok, %{paused: true, holds: ^holds_at_launch}} = OperatorState.load(state.operator_state_path)

    failed_path = Path.join(state.operator_state_path, "cannot-write")
    failed = down(issue, %{paused | operator_state_path: failed_path}, :normal)
    assert failed.operator.paused
    assert failed.operator_state_error == :review_hold_write_failed
    assert failed.retry_attempts == %{}

    assert {:ok, restored} = OperatorState.load(state.operator_state_path)
    restarted = %{state | operator: restored, review_reservations: %{}}
    assert {:reply, {:ok, _}, enabled} = control(restarted, :continue_intake, %{})
    refute Orchestrator.should_dispatch_issue_for_test(issue, enabled)
    assert enabled == dispatch(issue, enabled)
    request = %{"id" => issue.id, "reason" => "awaiting_review", "held_at" => recovery["held_at"]}
    assert {:reply, {:ok, %{holds: %{}}}, released} = control(enabled, :release, request)
    assert Orchestrator.should_dispatch_issue_for_test(issue, released)
  end

  @tag :tmp_dir
  test "reservation write failure prevents launch and known worker failures can retry", %{tmp_dir: root} do
    {issue, state} = profile_state(root)
    File.write!(state.operator_state_path, "occupied")
    failed_path = Path.join(state.operator_state_path, "cannot-write")
    paused = dispatch(issue, %{state | operator_state_path: failed_path})
    assert paused.operator.paused and paused.operator_state_error == :review_hold_write_failed
    assert paused.running == %{}
    refute_received {:started, _}

    File.rm!(state.operator_state_path)
    running = dispatch(issue, state)
    assert_receive {:started, {:ok, %{holds: holds}}}
    assert holds[issue.id]["recovered"]
    retried = down(issue, running, :failed)
    assert {:ok, %{holds: empty}} = OperatorState.load(state.operator_state_path)
    assert empty == %{} and retried.review_reservations == %{} and Map.has_key?(retried.retry_attempts, issue.id)
  end

  @tag :tmp_dir
  test "manual stop supersedes the reservation and releases only its own stopped run", %{tmp_dir: root} do
    {issue, state} = profile_state(root)
    running = dispatch(issue, state)
    assert_receive {:started, _}
    stamp = running.running[issue.id].started_at
    stop = fn token -> control(running, :stop, %{"identifier" => issue.identifier, "started_at" => token}) end

    assert {:reply, {:error, :issue_not_running}, _} = stop.(DateTime.to_iso8601(DateTime.add(stamp, -1, :microsecond)))
    assert {:reply, {:ok, saved}, stopped} = stop.(DateTime.to_iso8601(stamp))
    assert stopped.review_reservations == %{} and stopped.running == %{}
    assert {:ok, ^saved} = OperatorState.load(state.operator_state_path)
    assert %{"reason" => "Stopped by operator", "stopped_at" => token} = saved.holds[issue.id]
    release = fn req -> control(stopped, :release, req) end
    request = %{"id" => issue.id, "reason" => "Stopped by operator", "held_at" => token, "instruction" => "Check the boundary."}
    assert {:reply, {:error, :stale_review}, ^stopped} = release.(Map.take(request, ["id"]))
    assert {:reply, {:error, :stale_review}, ^stopped} = release.(%{request | "held_at" => "older-run"})
    assert {:reply, {:ok, released}, next} = release.(request)
    assert released.paused and released.holds == %{} and released.instructions[issue.id] == "Check the boundary."
    assert next.blocked == %{}
  end

  @tag :tmp_dir
  test "input-required has the same releasable token live and after restart", %{tmp_dir: root} do
    {issue, state} = profile_state(root)
    running = dispatch(issue, state)
    assert_receive {:started, {:ok, %{holds: recovered}}}
    active = put_in(running.running[issue.id].last_codex_event, :turn_input_required)
    blocked = down(issue, active, :normal)
    assert blocked.review_reservations == %{} and blocked.operator.holds == recovered
    assert blocked.blocked[issue.id].error =~ "input"
    assert {:ok, %{holds: ^recovered}} = OperatorState.load(state.operator_state_path)
    request = %{"id" => issue.id, "reason" => "awaiting_review", "held_at" => recovered[issue.id]["held_at"], "instruction" => "Use zero."}
    assert {:reply, {:ok, saved}, next} = control(blocked, :release, request)
    assert saved.holds == %{} and next.blocked == %{} and saved.instructions[issue.id] == "Use zero."
  end

  @tag :tmp_dir
  test "a failed task start and a confirmed terminal issue retire their reservations", %{tmp_dir: root} do
    {issue, state} = profile_state(root, {:error, :max_children})
    failed = dispatch(issue, state)
    assert_receive {:started, {:ok, %{holds: holds}}}
    assert holds[issue.id]["recovered"]
    assert failed.review_reservations == %{} and failed.running == %{} and Map.has_key?(failed.retry_attempts, issue.id)
    assert {:ok, %{holds: cleared}} = OperatorState.load(state.operator_state_path)
    assert cleared == %{}

    {issue, state} = profile_state(root)
    running = dispatch(issue, state)
    assert_receive {:started, {:ok, %{holds: fresh}}}
    assert fresh[issue.id]["recovered"]
    terminal = Orchestrator.reconcile_issue_states_for_test([%{issue | state: "Done"}], running)
    assert terminal.running == %{} and terminal.review_reservations == %{}
    assert {:ok, %{holds: cleared}} = OperatorState.load(state.operator_state_path)
    assert cleared == %{}
  end

  defp profile_state(root, start_reply \\ :ok) do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory", workspace_root: root, codex_command: "true")
    issue = %Issue{id: "issue-uuid", identifier: "ENG-42", title: "Sample task", state: "Todo", dispatchable: true}
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
    path = Path.join(root, "operator.json")
    parent = self()

    owner =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, _start} ->
            send(parent, {:started, OperatorState.load(path)})
            GenServer.reply(from, if(start_reply == :ok, do: {:ok, self()}, else: start_reply))
        end

        receive do
          {:"$gen_call", from, _terminate} -> GenServer.reply(from, :ok)
          :finish -> :ok
        end
      end)

    on_exit(fn -> send(owner, :finish) end)
    {issue, %State{operator_state_path: path, hold_for_review: true, task_supervisor: owner, codex_totals: %{}}}
  end

  defp control(state, action, params), do: Orchestrator.handle_call({:operator_control, action, params}, nil, state)

  defp dispatch(issue, state), do: Orchestrator.handle_retry_issue_lookup_for_test(issue, state, issue.id, 1, %{})

  defp down(issue, state, reason) do
    entry = state.running[issue.id]
    assert {:noreply, result} = Orchestrator.handle_info({:DOWN, entry.ref, :process, entry.pid, reason}, state)
    result
  end
end
