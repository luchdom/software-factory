defmodule SymphonyElixir.AppServerScopeTest do
  use SymphonyElixir.TestSupport

  @tag :tmp_dir
  test "only the active root can use input and tool request envelopes on a supported session", %{tmp_dir: root} do
    workspace = Path.join(root, "worktree")
    File.mkdir_p!(workspace)
    fixture = Path.join(root, "codex.py")

    File.write!(fixture, """
    import json,sys

    def read():
        return json.loads(sys.stdin.readline())

    def send(message):
        print(json.dumps(message), flush=True)

    def request(id,method,thread,turn,**fields):
        send({"id":id, "method":method, "params":dict(threadId=thread, turnId=turn, **fields)})

    def rejected(id):
        reply = read()
        assert reply["id"] == id and reply["error"]["code"] == -32000, reply

    initialize = read()
    send({"id":initialize["id"], "result":{"userAgent":"symphony-orchestrator/0.169.0 (fixture)"}})
    read()
    thread = read()
    send({"id":thread["id"], "result":{"thread":{"id":"root-thread"}}})
    turn = read()
    send({"id":turn["id"], "result":{"turn":{"id":"active-turn"}}})
    send({"method":"thread/started", "params":{"thread":{"id":"known-child","parentThreadId":"root-thread","agentRole":"qa"}}})
    request(11,"item/tool/requestUserInput","known-child","child-turn",questions=[],itemId="input",isBlocking=True)
    rejected(11)
    request(12,"item/commandExecution/requestApproval","root-thread","retired-turn",itemId="approval",startedAtMs=1)
    rejected(12)
    request(13,"item/tool/call","foreign-thread","active-turn",callId="bad",tool="sample",arguments={"scope":"foreign"})
    rejected(13)
    request(14,"mcpServer/elicitation/request","known-child",None,serverName="test")
    rejected(14)
    request(15,"turn/completed","foreign-thread","active-turn")
    rejected(15)
    request({"invalid":"id"},"turn/completed","root-thread","active-turn")
    request(16,"item/tool/call","root-thread","active-turn",callId="good",tool="sample",arguments={"scope":"root"})
    reply = read()
    assert reply["id"] == 16 and reply["result"]["success"], reply
    request(17,"item/tool/requestUserInput","root-thread","active-turn",questions=[],itemId="input",isBlocking=True)
    read()
    """)

    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: root, codex_command: "python3 #{inspect(fixture)}")
    issue = %Issue{id: "bound-issue", identifier: "ENG-42", title: "Validate scoping"}
    owner = self()

    callback = fn
      {:root, _, _, _, "root-thread", true, false, _port} ->
        {:ok, nil}

      {:turn, _, "root-thread", "active-turn"} ->
        :ok

      {:notification, _, _, %{"method" => "thread/started"}, _at} ->
        send(owner, :known_child)
        {:ok, []}

      {:port_loss, _, _, _, :turn_input_required} ->
        :ok
    end

    executor = fn tool, args ->
      send(owner, {:tool, tool, args})
      %{"success" => true, "output" => "ok"}
    end

    assert {:error, {:turn_input_required, %{"id" => 17}}} =
             AppServer.run(workspace, "Report the selected issue", issue, runtime: callback, tool_executor: executor)

    assert_received :known_child
    assert_received {:tool, "sample", %{"scope" => "root"}}
    refute_received {:tool, _, _}
  end
end
