defmodule SymphonyElixir.AppServerSettingsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{PathSafety, WorkflowReporting}

  @tag :tmp_dir
  test "an admitted worker keeps its launch, policies and deadlines across a workflow reload", %{tmp_dir: root} do
    root_a = Path.join(root, "a")
    root_b = Path.join(root, "b")
    workspace = Path.join(root_a, "ENG-47")
    Enum.each([workspace, root_b], &File.mkdir_p!/1)
    assert {:ok, workspace} = PathSafety.canonicalize(workspace)

    fixture = Path.join(root, "app_server.py")
    transcript = Path.join(root, "transcript.jsonl")
    File.write!(fixture, delayed_app_server())
    launcher = "python3 #{inspect(fixture)} #{inspect(transcript)}"
    workflow = Workflow.workflow_file_path()

    write_workflow_file!(workflow,
      tracker_kind: "memory",
      workspace_root: root_a,
      codex_command: launcher <> " A",
      codex_approval_policy: "on-request",
      codex_thread_sandbox: "read-only",
      codex_turn_sandbox_policy: %{"type" => "readOnly"},
      codex_read_timeout_ms: 2_000,
      codex_turn_timeout_ms: 2_000
    )

    admitted = Config.settings!()
    admitted_root = Config.local_workspace_root()

    write_workflow_file!(workflow,
      tracker_kind: "memory",
      workspace_root: root_b,
      codex_command: launcher <> " B",
      codex_approval_policy: "never",
      codex_thread_sandbox: "workspace-write",
      codex_read_timeout_ms: 5,
      codex_turn_timeout_ms: 5
    )

    current = Config.settings!()
    assert current.codex.command == launcher <> " B"
    assert current.codex.read_timeout_ms == 5
    assert current.codex.turn_timeout_ms == 5
    assert Config.local_workspace_root() != admitted_root

    opts = [settings: admitted, workspace_root: admitted_root]
    assert {:ok, session} = AppServer.start_session(workspace, opts)

    try do
      assert {:ok, [%{"id" => "specialist", "agentRole" => "qa"}]} = AppServer.read_agent_threads(session, ["specialist"])
      issue = %Issue{id: "eng-47", identifier: "ENG-47", title: "Verify the captured worker settings"}

      assert {:ok, %{thread_id: "root-thread", turn_id: "turn-1"}} = AppServer.run_turn(session, "First turn", issue)
      assert {:ok, %{thread_id: "root-thread", turn_id: "turn-2"}} = AppServer.run_turn(session, "Continue", issue)

      records = transcript |> File.stream!() |> Enum.map(&Jason.decode!/1)
      assert [%{"launch" => "A"} | requests] = records
      assert [%{"params" => thread}] = Enum.filter(requests, &(&1["method"] == "thread/start"))
      assert %{"cwd" => ^workspace, "approvalPolicy" => "on-request", "sandbox" => "read-only", "dynamicTools" => []} = thread
      assert [first, follow_up] = Enum.filter(requests, &(&1["method"] == "turn/start"))
      assert first["id"] != follow_up["id"]

      for turn <- [first, follow_up] do
        assert %{"cwd" => ^workspace, "approvalPolicy" => "on-request", "sandboxPolicy" => %{"type" => "readOnly"}} = turn["params"]
      end
    after
      AppServer.stop_session(session)
    end
  end

  for {method, event} <- [{"turn/completed", :turn_completed}, {"turn/failed", :turn_failed}, {"turn/cancelled", :turn_cancelled}] do
    @tag :tmp_dir
    test "settles an admitted specialist lookup after #{method}", %{tmp_dir: root} do
      workspace = Path.join(root, "ENG-48")
      File.mkdir_p!(workspace)
      fixture = Path.join(root, "terminal_app_server.py")
      File.write!(fixture, terminal_app_server())

      write_workflow_file!(Workflow.workflow_file_path(),
        tracker_kind: "memory",
        workspace_root: root,
        codex_command: "python3 #{inspect(fixture)} #{unquote(method)}",
        codex_read_timeout_ms: 2_000,
        codex_turn_timeout_ms: 2_000
      )

      test = self()
      definition = %{version: 1, roles: [%{id: "qa"}], stages: []}
      authority = start_supervised!({Task, fn -> observe_after_terminal(test, WorkflowReporting.new(definition, "root-thread")) end})

      runtime = fn
        {:root, _, _, _, "root-thread", true, true, _} ->
          {:ok, nil}

        {:turn, _, "root-thread", "turn-1"} ->
          :ok

        {:port_loss, _, "root-thread", "turn-1", _} ->
          :ok

        event ->
          send(test, {:runtime_event, event})
          {:pending, :gen_server.send_request(authority, event)}
      end

      terminal = fn
        %{event: unquote(event)} -> send(authority, :terminal)
        _message -> :ok
      end

      issue = %Issue{id: "eng-48", identifier: "ENG-48", title: "Settle specialist metadata"}
      opts = [runtime: runtime, report_definition: definition, on_message: terminal]

      result = AppServer.run(workspace, "Finish the fixture turn", issue, opts)
      assert terminal_event(result) == unquote(event)
      assert_received {:fixture_roster, [%{id: "specialist", parent_id: "root-thread", role: "qa", status: "completed"}]}
      refute_received {:runtime_event, {:report, _, _, _, _, _, _}}
    end
  end

  defp terminal_event({:ok, %{thread_id: "root-thread", turn_id: "turn-1"}}), do: :turn_completed
  defp terminal_event({:error, {event, %{"threadId" => "root-thread", "turn" => %{"id" => "turn-1"}}}}), do: event

  defp observe_after_terminal(test, state) do
    receive do
      {:"$gen_call", from, {:notification, _generation, turn, notification, _at}} ->
        {state, ids} = WorkflowReporting.notification(state, notification, turn)

        receive do
          :terminal -> GenServer.reply(from, {:ok, ids})
        end

        receive do
          {:"$gen_call", from, {:thread_read, _generation, ^turn, id, metadata}} ->
            state = WorkflowReporting.lookup_result(state, id, metadata)
            send(test, {:fixture_roster, WorkflowReporting.public(state).agents})
            GenServer.reply(from, :ok)
        end
    end
  end

  defp terminal_app_server do
    """
    import json
    import sys
    import time

    terminal = sys.argv[1]
    status = {"turn/completed": "completed", "turn/failed": "failed", "turn/cancelled": "interrupted"}[terminal]

    def send(frame):
        print(json.dumps(frame), flush=True)

    for line in sys.stdin:
        request = json.loads(line)
        method = request.get("method")
        if method == "initialized":
            continue
        if method == "initialize":
            result = {"userAgent": "symphony-orchestrator/0.169.0 (fixture)"}
        elif method == "thread/start":
            result = {"thread": {"id": "root-thread"}}
        elif method == "turn/start":
            result = {"turn": {"id": "turn-1"}}
        elif method == "thread/read":
            assert request["params"] == {"threadId": "specialist", "includeTurns": False}
            send({"id": request["id"], "method": "item/tool/call", "params": {
                "callId": "late", "threadId": "root-thread", "turnId": "turn-1",
                "tool": "symphony_report", "arguments": {"type": "stage_enter", "stage": "plan"}
            }})
            time.sleep(0.03)
            result = {"thread": {"id": "specialist", "parentThreadId": "root-thread", "agentRole": "qa"}}
        else:
            raise ValueError(method)

        send({"id": request["id"], "result": result})
        if method == "turn/start":
            send({"method": "item/completed", "params": {
                "threadId": "root-thread", "turnId": "turn-1", "completedAtMs": 1,
                "item": {"type": "subAgentActivity", "kind": "completed", "id": "subagent-completed-nested-turn",
                         "agentThreadId": "specialist", "agentPath": "/root/qa", "model": None, "reasoningEffort": None}
            }})
            send({"method": "turn/completed", "params": {"threadId": "specialist", "turn": {"id": "turn-1", "status": "failed"}}})
            send({"method": terminal, "params": {"threadId": "root-thread", "turn": {"id": "old-turn", "status": status}}})
            send({"method": terminal, "params": {"threadId": "root-thread", "turn": {"id": "turn-1", "status": status}}})
    """
  end

  defp delayed_app_server do
    """
    import json
    import sys
    import time

    transcript, launch = sys.argv[1:]
    with open(transcript, "w", encoding="utf-8", buffering=1) as log:
        print(json.dumps({"launch": launch}), file=log)
        turn = 0

        for line in sys.stdin:
            request = json.loads(line)
            print(json.dumps(request), file=log)
            method = request["method"]

            if method == "initialized":
                continue
            if method == "initialize":
                result = {"userAgent": "symphony-orchestrator/0.169.0 (fixture)"}
            elif method == "thread/start":
                result = {"thread": {"id": "root-thread"}}
            elif method == "thread/read":
                result = {"thread": {"id": request["params"]["threadId"], "agentRole": "qa"}}
            elif method == "turn/start":
                turn += 1
                result = {"turn": {"id": f"turn-{turn}"}}
            else:
                raise ValueError(method)

            time.sleep(0.08)
            print(json.dumps({"id": request["id"], "result": result}), flush=True)
            if method == "turn/start":
                time.sleep(0.08)
                params = {"threadId": "root-thread", "turn": result["turn"]}
                print(json.dumps({"method": "turn/completed", "params": params}), flush=True)
    """
  end
end
