defmodule SymphonyElixir.Codex.RuntimeStreamTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Codex.RuntimeStream
  alias SymphonyElixir.WorkflowReporting

  test "rejects mismatched roots and replays decisions by call ID instead of RPC ID" do
    port = echo_port()
    caller = self()

    callbacks(
      fn event ->
        send(caller, event)
        {:ok, %{"occurrence_id" => "entered"}}
      end,
      port
    )

    in_turn(port, fn ->
      args = %{"type" => "stage_enter", "stage" => "plan"}
      assert :handled = RuntimeStream.dispatch(port, tool_call(7, "same-call", args, thread: "child"))
      assert {7, false, %{"error" => "wrong_port_or_turn"}} = result(port)
      assert :handled = RuntimeStream.dispatch(port, tool_call(7, "same-call", args, turn: "retired"))
      assert {7, false, %{"error" => "wrong_port_or_turn"}} = result(port)
      refute_receive {:report, _, _, _, _, _, _}
      assert :handled = RuntimeStream.dispatch(port, tool_call(7, "same-call", args))
      assert_receive {:report, "port-generation", "root-thread", "active-turn", %{"call_id" => "same-call", "rpc_id" => 7}, ^args, _deadline}
      assert {7, true, %{"occurrence_id" => "entered"}} = result(port)
      assert :handled = RuntimeStream.dispatch(port, tool_call("new-rpc", "same-call", args))
      assert {"new-rpc", true, %{"occurrence_id" => "entered"}} = result(port)
      assert :handled = RuntimeStream.dispatch(port, tool_call(8, "same-call", %{args | "stage" => "audit"}))
      assert {8, false, %{"error" => "conflicting_replay"}} = result(port)
      refute_receive {:report, _, _, _, _, _, _}
    end)

    assert :handled = RuntimeStream.dispatch(port, tool_call(9, "late-call", %{}))
    assert {9, false, %{"error" => "reporting_unavailable"}} = result(port)
  end

  test "a deferred answer leaves other events and bounded metadata replies serviceable" do
    port = echo_port()
    caller = self()

    callbacks(
      fn
        {:report, _, _, _, _, _, _} ->
          {:ok, :defer}

        {:notification, _, _, %{"method" => "item/completed"}, _at} ->
          {:ok, ["child-one", "unavailable-child"]}

        {:notification, _, _, _, _} ->
          {:error, :stale_attempt}

        event ->
          send(caller, event)
          :ok
      end,
      port
    )

    in_turn(port, fn ->
      args = %{"type" => "owner_ask", "occurrence_id" => "entry", "question" => "Select a path"}
      assert :handled = RuntimeStream.dispatch(port, tool_call(7, "ask", args))
      assert :handled = RuntimeStream.dispatch(port, tool_call(8, "ask", args))
      refute_receive {^port, {:data, _}}
      assert :pass = RuntimeStream.dispatch(port, {:ok, %{"method" => "item/completed"}})
      assert %{"id" => rpc, "method" => "thread/read", "params" => %{"includeTurns" => false, "threadId" => "child-one"}} = frame(port)
      assert %{"id" => failed_read, "method" => "thread/read", "params" => %{"threadId" => "unavailable-child"}} = frame(port)
      assert :handled = RuntimeStream.dispatch(port, {:ok, %{"id" => failed_read, "error" => %{"code" => -32_602}}})
      assert_receive {:thread_read, "port-generation", "active-turn", "unavailable-child", nil}
      assert :pass = RuntimeStream.dispatch(port, {:ok, %{"method" => "thread/status/changed"}})
      assert :pass = RuntimeStream.dispatch(port, {:ok, %{"id" => "unknown-response", "result" => %{"thread" => %{"id" => "outside"}}}})

      metadata = %{
        "id" => "child-one",
        "parentThreadId" => "root-thread",
        "agentRole" => "auditor",
        "status" => %{"type" => "idle"},
        "source" => %{"subAgent" => %{"thread_spawn" => %{"parent_thread_id" => "root-thread", "agent_role" => "auditor"}}}
      }

      thread =
        metadata
        |> Map.merge(%{"preview" => "Private task prompt", "cwd" => "/private", "turns" => [%{"reasoning" => "Private deliberation"}]})
        |> put_in(["source", "subAgent", "thread_spawn", "agent_nickname"], "private-nickname")

      assert :handled = RuntimeStream.dispatch(port, {:ok, %{"id" => rpc, "result" => %{"thread" => thread}}})
      assert_receive {:thread_read, "port-generation", "active-turn", "child-one", ^metadata}

      reply = %{"handle" => "secret-recovery-handle", "receipt" => %{"id" => "saved-reply"}}
      assert :ok = RuntimeStream.deliver(port, "wrong-port", "active-turn", "ask", reply)
      assert :ok = RuntimeStream.deliver(port, "port-generation", "old-turn", "ask", reply)
      assert :ok = RuntimeStream.deliver(port, "port-generation", "active-turn", "different", reply)
      refute_receive {^port, {:data, _}}
      assert :ok = RuntimeStream.deliver(port, "port-generation", "active-turn", "ask", reply)
      assert {8, true, ^reply} = result(port)
      assert {7, true, ^reply} = result(port)
      assert :handled = RuntimeStream.dispatch(port, tool_call(10, "ask", args))
      assert {10, true, ^reply} = result(port)
    end)
  end

  test "validates arguments and bounds duplicate delivery while a receipt is pending" do
    port = echo_port()
    callbacks(fn _ -> {:ok, :defer} end, port)

    in_turn(port, fn ->
      invalid = tool_call(8, "invalid", [])
      assert :handled = RuntimeStream.dispatch(port, invalid)
      assert {8, false, %{"error" => "invalid_report_or_call_limit"}} = result(port)
      {:ok, missing} = tool_call(8, "missing", %{})
      missing = update_in(missing["params"], &Map.delete(&1, "arguments"))
      assert :handled = RuntimeStream.dispatch(port, {:ok, missing})
      assert {8, false, %{"error" => "invalid_report"}} = result(port)

      for id <- 10..17 do
        assert :handled = RuntimeStream.dispatch(port, tool_call(id, "ask", %{"type" => "owner_ask"}))
      end

      assert :handled = RuntimeStream.dispatch(port, tool_call(17, "ask", %{"type" => "owner_ask"}))
      assert :handled = RuntimeStream.dispatch(port, tool_call(18, "ask", %{"type" => "owner_ask"}))
      assert {18, false, %{"error" => "too_many_replays"}} = result(port)
    end)
  end

  test "a queued scheduler report keeps the port loop serviceable and returns the accepted reply" do
    port = echo_port()
    observer = self()

    authority =
      spawn(fn ->
        receive do
          {:"$gen_call", from, {:report, _, _, _, _, _, _}} ->
            send(observer, :authority_received)

            receive do
              :release -> GenServer.reply(from, {:ok, %{"occurrence_id" => "accepted-after-queue"}})
            end
        end
      end)

    callbacks(
      fn
        {:report, _, _, _, _, _, _} = event -> {:pending, :gen_server.send_request(authority, event)}
        {:notification, _, _, _, _} -> send(observer, :notification_processed)
      end,
      port
    )

    in_turn(port, fn ->
      args = %{"type" => "stage_enter", "stage" => "plan"}
      assert :handled = RuntimeStream.dispatch(port, tool_call(19, "queued", args))
      assert_receive :authority_received
      assert :handled = RuntimeStream.dispatch(port, tool_call(20, "queued", args))
      assert :pass = RuntimeStream.dispatch(port, {:ok, %{"method" => "thread/status/changed"}})
      assert_received :notification_processed
      refute_receive {^port, {:data, _}}

      send(authority, :release)
      assert_receive {[:alias | reference], {:ok, _}} = response
      assert is_reference(reference)
      assert :ok = RuntimeStream.receive_response(port, response)
      assert {20, true, %{"occurrence_id" => "accepted-after-queue"}} = result(port)
      assert {19, true, %{"occurrence_id" => "accepted-after-queue"}} = result(port)
      assert :ok = RuntimeStream.receive_response(port, :unrelated)
    end)

    assert :ok = RuntimeStream.receive_response(port, :turn_retired)
  end

  test "an authority exit does not leave an accepted report behind" do
    port = echo_port()
    authority = spawn(fn -> Process.sleep(:infinity) end)
    callbacks(fn event -> {:pending, :gen_server.send_request(authority, event)} end, port)

    in_turn(port, fn ->
      assert :handled = RuntimeStream.dispatch(port, tool_call(22, "unavailable", %{"type" => "stage_enter"}))
      Process.exit(authority, :kill)
      assert_receive {:DOWN, _, :process, ^authority, :killed} = response
      assert :ok = RuntimeStream.receive_response(port, response)
      assert {22, false, %{"error" => "runtime_unavailable"}} = result(port)
    end)
  end

  test "settlement reads one correlated metadata frame split by the line port" do
    port = echo_port()
    specialist_callbacks(port)

    in_turn(port, fn ->
      rpc = request_specialist(port)
      metadata = %{"id" => "child", "parentThreadId" => "root-thread", "agentRole" => "qa"}
      thread = Map.put(metadata, "preview", String.duplicate("x", 5_000))
      assert Port.command(port, Jason.encode!(%{"id" => rpc, "result" => %{"thread" => thread}}) <> "\n")

      assert :ok = RuntimeStream.settle(port)
      assert_received {:thread_read, "port-generation", "active-turn", "child", ^metadata}
    end)
  end

  test "routes child lifecycle metadata under the bound owner turn" do
    port = echo_port()
    observer = self()
    callbacks(&send(observer, &1), port)

    in_turn(port, fn ->
      turn = %{"id" => "child-turn", "status" => "inProgress"}
      params = %{"threadId" => "child", "turn" => turn}
      started = %{"method" => "turn/started", "params" => params}
      raw = put_in(started, ["params", "turn", "items"], [%{"text" => "Unrelated private prompt"}])
      assert :pass = RuntimeStream.dispatch(port, {:ok, raw})
      assert_received {:notification, "port-generation", "active-turn", ^started, _}

      completed = %{"method" => "turn/completed", "params" => %{params | "turn" => %{turn | "status" => "completed"}}}
      assert :pass = RuntimeStream.dispatch(port, {:ok, completed})
      assert_received {:notification, "port-generation", "active-turn", ^completed, _}

      root_completed = put_in(completed, ["params", "threadId"], "root-thread")
      assert :pass = RuntimeStream.dispatch(port, {:ok, root_completed})
      assert :pass = RuntimeStream.dispatch(port, {:ok, %{"method" => "turn/started"}})
      refute_received {:notification, _, _, _, _}
    end)
  end

  test "a raw continuation reopens a child completed during the prior root settlement" do
    port = echo_port()
    projection = start_supervised!({Agent, fn -> WorkflowReporting.new(nil, "root-thread") end})

    callbacks(
      fn
        {:notification, _, turn, message, _} ->
          Agent.get_and_update(projection, fn state ->
            {state, lookups} = WorkflowReporting.notification(state, message, turn)
            {{:ok, lookups}, state}
          end)

        {:thread_read, _, _, id, metadata} ->
          Agent.update(projection, &WorkflowReporting.lookup_result(&1, id, metadata))
      end,
      port
    )

    session = %{port: port, port_generation: "port-generation", thread_id: "root-thread", reporting?: false, supported?: true}

    turn_frame = fn method, id, status ->
      %{"method" => method, "params" => %{"threadId" => "tracked-child", "turn" => %{"id" => id, "status" => status}}}
    end

    RuntimeStream.during_turn(session, "first-root-turn", 1_000, fn ->
      child = %{"id" => "tracked-child", "parentThreadId" => "root-thread"}
      message = %{"method" => "thread/started", "params" => %{"thread" => child}}
      assert :pass = RuntimeStream.dispatch(port, {:ok, message})
      assert :pass = RuntimeStream.dispatch(port, {:ok, turn_frame.("turn/started", "first-child-turn", "inProgress")})

      rpc = request_specialist(port, "first-root-turn")
      terminal = turn_frame.("turn/completed", "first-child-turn", "completed")
      reply = %{"id" => rpc, "error" => %{"code" => -32_602}}
      assert Port.command(port, [Jason.encode!(terminal), "\n", Jason.encode!(reply), "\n"])
      assert :ok = RuntimeStream.settle(port)
      assert Agent.get(projection, & &1.agents["tracked-child"].status) == "completed"
    end)

    RuntimeStream.during_turn(session, "next-root-turn", 1_000, fn ->
      assert :pass = RuntimeStream.dispatch(port, {:ok, turn_frame.("turn/started", "fresh-child-turn", "inProgress")})
      assert Agent.get(projection, & &1.agents["tracked-child"].status) == "working"
    end)
  end

  test "settlement drops a monitored observation when its authority exits" do
    port = echo_port()

    authority =
      start_supervised!(
        {Task,
         fn ->
           receive do
             :stop -> :ok
           end
         end}
      )

    monitor = Process.monitor(authority)
    callbacks(fn event -> {:pending, :gen_server.send_request(authority, event)} end, port)

    in_turn(port, fn ->
      assert :pass = RuntimeStream.dispatch(port, {:ok, %{"method" => "thread/status/changed"}})
      send(authority, :stop)
      assert_receive {:DOWN, ^monitor, :process, ^authority, :normal}

      assert :ok = RuntimeStream.settle(port)
      refute_receive {:DOWN, _, :process, ^authority, _}, 30
      refute_received {^port, {:data, _}}
    end)
  end

  test "settlement returns when the app-server port exits before replying" do
    port = Port.open({:spawn_executable, System.find_executable("head")}, [:binary, :exit_status, line: 4_096, args: ["-n", "1"]])
    specialist_callbacks(port)

    in_turn(port, fn ->
      request_specialist(port)
      assert :ok = RuntimeStream.settle(port)
      refute_receive {^port, {:exit_status, _}}, 30
      refute_received {:thread_read, _, _, _, _}
    end)
  end

  test "settlement stops waiting for an unresponsive app-server port" do
    port = echo_port()
    specialist_callbacks(port)

    in_turn(port, fn ->
      request_specialist(port)
      started = System.monotonic_time(:millisecond)
      assert :ok = RuntimeStream.settle(port)

      assert System.monotonic_time(:millisecond) - started >= 150
      assert RuntimeStream.remaining(port, 1_000) > 0
      refute_received {:thread_read, _, _, _, _}
    end)
  end

  test "invalid stage finish gives the coordinator a bounded correction" do
    port = echo_port()
    callbacks(fn _ -> {:error, :invalid_report} end, port)

    in_turn(port, fn ->
      args = %{"type" => "stage_finish", "stage" => "plan", "outcome" => "completed"}
      assert :handled = RuntimeStream.dispatch(port, tool_call(10, "finish", args))
      assert {10, false, %{"error" => "invalid_report", "hint" => hint}} = result(port)
      assert hint =~ "Copy occurrence_id"
      assert hint =~ "Omit stage"
      assert hint =~ "reason and next_action"
      assert hint =~ "A new failed or blocked stage requires a reason"
    end)
  end

  test "buffers useful startup frames in order, then clears the port" do
    port = echo_port()
    callbacks(fn _ -> :ok end, port)
    assert RuntimeStream.bound?(port)
    assert :ok = RuntimeStream.buffer(port, %{"method" => "account/updated"}, "ignored")
    assert :ok = RuntimeStream.buffer(port, %{"method" => "thread/started"}, "first")
    assert :ok = RuntimeStream.buffer(port, %{"method" => "item/tool/call"}, "second")
    assert :ok = RuntimeStream.buffer(port, %{"id" => 40}, "ignored")
    assert "first" == RuntimeStream.pop(port)
    assert "second" == RuntimeStream.pop(port)
    assert nil == RuntimeStream.pop(port)

    in_turn(port, fn ->
      assert RuntimeStream.remaining(port, 1_000) in 1..1_000
    end)

    assert :ok = RuntimeStream.close(port)
    refute RuntimeStream.bound?(port)
    assert :ok = RuntimeStream.buffer(port, %{"method" => "thread/started"}, "ignored")
  end

  defp callbacks(fun, port), do: RuntimeStream.open(port, fun)

  defp specialist_callbacks(port) do
    observer = self()

    callbacks(
      fn
        {:notification, _, _, _, _} -> {:ok, ["child"]}
        event -> send(observer, event)
      end,
      port
    )
  end

  defp request_specialist(port, turn \\ "active-turn") do
    activity = %{"type" => "subAgentActivity", "id" => "call_fixture", "kind" => "completed", "agentThreadId" => "child"}
    params = %{"threadId" => "root-thread", "turnId" => turn, "item" => activity}
    assert :pass = RuntimeStream.dispatch(port, {:ok, %{"method" => "item/completed", "params" => params}})
    assert %{"id" => rpc, "method" => "thread/read", "params" => %{"threadId" => "child", "includeTurns" => false}} = frame(port)
    rpc
  end

  defp in_turn(port, fun) do
    session = %{port: port, port_generation: "port-generation", thread_id: "root-thread", reporting?: true, supported?: true}
    RuntimeStream.during_turn(session, "active-turn", 1_000, fun)
  end

  defp tool_call(rpc, id, args, opts \\ []) do
    {:ok,
     %{
       "id" => rpc,
       "method" => "item/tool/call",
       "params" => %{
         "callId" => id,
         "threadId" => Keyword.get(opts, :thread, "root-thread"),
         "turnId" => Keyword.get(opts, :turn, "active-turn"),
         "tool" => "symphony_report",
         "arguments" => args
       }
     }}
  end

  defp echo_port do
    Port.open({:spawn_executable, System.find_executable("cat")}, [:binary, line: 4_096])
  end

  defp result(port) do
    assert %{"id" => id, "result" => %{"success" => success, "contentItems" => [%{"type" => "inputText", "text" => text}]}} = frame(port)
    {id, success, Jason.decode!(text)}
  end

  defp frame(port) do
    assert_receive {^port, {:data, {:eol, data}}}, 1_000
    Jason.decode!(data)
  end
end
