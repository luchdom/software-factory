defmodule SymphonyElixir.Codex.RuntimeStream do
  @moduledoc """
  Correlates coordinator reports and bounded specialist lookups on the worker's app-server port.
  """

  alias SymphonyElixir.WorkflowReporting

  @active {__MODULE__, :active}
  @turn_notifications ~w(turn/started turn/completed)
  @notifications ~w(thread/started thread/status/changed thread/tokenUsage/updated item/completed) ++ @turn_notifications
  @prefetched @notifications ++ ~w(item/tool/call item/tool/requestUserInput turn/failed turn/cancelled)
  @max_replays 256
  @settle_ms 200
  @settlement_labels [:specialist, :metadata]

  @spec open(port(), (tuple() -> term())) :: :ok
  def open(port, callback) do
    Process.put({__MODULE__, port}, %{callback: callback, buffer: :queue.new()})
    :ok
  end

  @spec close(port()) :: :ok
  def close(port) do
    Process.delete({__MODULE__, port})
    :ok
  end

  @spec bound?(port()) :: boolean()
  def bound?(port), do: Process.get({__MODULE__, port}) != nil

  @spec buffer(port(), map(), String.t()) :: :ok
  def buffer(port, %{"method" => method}, raw) do
    case Process.get({__MODULE__, port}) do
      %{buffer: queue} = channel when method in @prefetched ->
        if :queue.len(queue) < 128 do
          Process.put({__MODULE__, port}, %{channel | buffer: :queue.in(raw, queue)})
        end

      _ ->
        :ok
    end

    :ok
  end

  def buffer(_port, _payload, _raw), do: :ok

  @spec pop(port()) :: String.t() | nil
  def pop(port) do
    with %{buffer: queue} = channel <- Process.get({__MODULE__, port}),
         {{:value, raw}, remaining} <- :queue.out(queue) do
      Process.put({__MODULE__, port}, %{channel | buffer: remaining})
      raw
    else
      _ -> nil
    end
  end

  @spec during_turn(map(), String.t(), pos_integer(), (-> result)) :: result when result: term()
  def during_turn(session, turn, timeout, function) do
    case Process.get({__MODULE__, session.port}) do
      %{callback: callback} ->
        Process.put(@active, %{
          callback: callback,
          port: session.port,
          generation: session.port_generation,
          root: session.thread_id,
          turn: turn,
          reporting?: session.reporting?,
          supported?: session.supported?,
          deadline: System.monotonic_time(:millisecond) + timeout,
          calls: %{},
          lookups: %{},
          requests: :gen_server.reqids_new()
        })

      nil ->
        :ok
    end

    function.()
  after
    Process.delete(@active)
  end

  @spec remaining(port(), pos_integer()) :: non_neg_integer()
  def remaining(port, timeout) do
    case Process.get(@active) do
      %{port: ^port, reporting?: true, deadline: deadline} -> max(0, deadline - System.monotonic_time(:millisecond))
      _ -> timeout
    end
  end

  @spec dispatch(port(), {:ok, term()} | {:error, term()}) :: :handled | :pass
  def dispatch(port, {:ok, %{"id" => rpc_id, "method" => "item/tool/call", "params" => %{"tool" => "symphony_report"} = params}}) do
    case Process.get(@active) do
      %{port: ^port, root: root, turn: turn, reporting?: true} = state ->
        if valid_rpc_id?(rpc_id) and params["threadId"] == root and params["turnId"] == turn and
             WorkflowReporting.protocol_id?(params["callId"]) and is_nil(params["namespace"]) do
          execute_report(state, rpc_id, params)
        else
          send_report_error(port, rpc_id, :wrong_port_or_turn)
        end

      _ ->
        send_report_error(port, rpc_id, :reporting_unavailable)
    end

    :handled
  end

  def dispatch(port, {:ok, %{"id" => id} = payload}) when is_binary(id) and not is_map_key(payload, "method") do
    case Process.get(@active) do
      %{port: ^port, lookups: lookups} = state when is_map_key(lookups, id) ->
        {thread_id, remaining} = Map.pop(lookups, id)

        thread =
          case payload["result"] do
            %{"thread" => %{} = metadata} -> specialist_metadata(metadata)
            _ -> nil
          end

        Process.put(@active, %{state | lookups: remaining})
        handle_callback(state.callback.({:thread_read, state.generation, state.turn, thread_id, thread}), :metadata)
        :handled

      _ ->
        :pass
    end
  end

  def dispatch(port, {:ok, %{"method" => method} = notification})
      when method in @notifications and not is_map_key(notification, "id") do
    case Process.get(@active) do
      %{port: ^port, supported?: true} = state ->
        case notification_observation(notification, state.root) do
          {label, observation} ->
            event = {:notification, state.generation, state.turn, observation, DateTime.utc_now()}
            handle_callback(state.callback.(event), label)

          nil ->
            :ok
        end

      _ ->
        :ok
    end

    :pass
  end

  def dispatch(_port, _decoded), do: :pass

  @spec settle(port()) :: :ok
  def settle(port) do
    case Process.get(@active) do
      %{port: ^port, supported?: true, deadline: deadline} ->
        settle(port, [], min(deadline, System.monotonic_time(:millisecond) + @settle_ms))

      _ ->
        :ok
    end
  end

  defp settle(port, partial, deadline) do
    %{requests: requests, lookups: lookups} = Process.get(@active)
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 and (map_size(lookups) > 0 or Enum.any?(:gen_server.reqids_to_list(requests), fn {_id, label} -> label in @settlement_labels end)) do
      receive do
        {^port, {:data, {:eol, chunk}}} ->
          # Child terminals have their own scope on the same bound port.
          case Jason.decode(IO.iodata_to_binary([partial, chunk])) do
            {:ok, %{"id" => id} = reply} when is_binary(id) and is_map_key(lookups, id) and not is_map_key(reply, "method") ->
              dispatch(port, {:ok, reply})

            {:ok, %{"method" => "turn/completed"} = notification} when not is_map_key(notification, "id") ->
              dispatch(port, {:ok, notification})

            _ ->
              :ok
          end

          settle(port, [], deadline)

        {^port, {:data, {:noeol, chunk}}} ->
          settle(port, [partial, chunk], deadline)

        {[:alias | reference], _} = reply when is_reference(reference) ->
          receive_response(port, reply, @settlement_labels)
          settle(port, partial, deadline)

        {:DOWN, reference, :process, _pid, _reason} = reply when is_reference(reference) ->
          receive_response(port, reply, @settlement_labels)
          settle(port, partial, deadline)

        {^port, {:exit_status, _}} ->
          :ok
      after
        remaining -> :ok
      end
    else
      :ok
    end
  end

  @spec receive_response(port(), term()) :: :ok
  def receive_response(port, message), do: receive_response(port, message, :all)

  defp receive_response(port, message, allowed) do
    case Process.get(@active) do
      %{port: ^port, requests: requests} = state ->
        response = :gen_server.check_response(message, requests, true)
        accept_response(state, response, allowed)

      _ ->
        :ok
    end
  end

  defp accept_response(state, {{:reply, result}, label, requests}, allowed), do: accept_reply(state, requests, label, result, allowed)

  defp accept_response(state, {{:error, _reason}, label, requests}, allowed),
    do: accept_reply(state, requests, label, {:error, :runtime_unavailable}, allowed)

  defp accept_response(_state, _missing, _allowed), do: :ok

  defp accept_reply(state, requests, label, result, allowed) do
    Process.put(@active, %{state | requests: requests})
    if allowed == :all or label in allowed, do: handle_observation(label, result)
    :ok
  end

  defp notification_observation(%{"method" => method, "params" => %{"threadId" => id, "turn" => %{"id" => turn, "status" => status}}}, root)
       when method in @turn_notifications and is_binary(id) and id != root and is_binary(turn) and is_binary(status) do
    {:specialist, %{"method" => method, "params" => %{"threadId" => id, "turn" => %{"id" => turn, "status" => status}}}}
  end

  defp notification_observation(%{"method" => method}, _root) when method in @turn_notifications, do: nil
  defp notification_observation(notification, _root), do: {notification_label(notification), notification}

  defp notification_label(%{"method" => method}) when method in ~w(thread/started thread/status/changed), do: :specialist

  defp notification_label(%{"method" => "item/completed", "params" => %{"item" => %{"type" => type}}})
       when type in ~w(subAgentActivity collabAgentToolCall),
       do: :specialist

  defp notification_label(_notification), do: :notification

  defp handle_callback({:pending, request}, label) do
    state = Process.get(@active)
    Process.put(@active, %{state | requests: :gen_server.reqids_add(request, label, state.requests)})
    :ok
  end

  defp handle_callback(result, label), do: handle_observation(label, result)

  defp handle_observation({:report, call_id}, result) do
    state = Process.get(@active)
    call = state.calls[call_id]

    case with_report_hint(call.args, result) do
      {:ok, :defer} ->
        put_call(state, call_id, %{call | result: :deferred})

      reply ->
        Enum.each(call.rpc_ids, &send_report_result(state.port, &1, reply))
        put_call(state, call_id, %{call | result: reply, rpc_ids: []})
    end
  end

  defp handle_observation(label, {:ok, ids}) when label in [:notification, :specialist], do: request_metadata(Process.get(@active), ids)
  defp handle_observation(_label, _result), do: :ok

  @spec deliver(port(), String.t(), String.t(), String.t(), map()) :: :ok
  def deliver(port, generation, turn, call_id, receipt) do
    case Process.get(@active) do
      %{port: ^port, generation: ^generation, turn: ^turn, calls: calls} = state ->
        case calls[call_id] do
          %{result: :deferred} = call ->
            result = {:ok, receipt}
            Enum.each(call.rpc_ids, &send_report_result(port, &1, result))
            put_call(state, call_id, %{call | result: result, rpc_ids: []})

          _ ->
            :ok
        end

      _ ->
        :ok
    end
  end

  defp execute_report(state, rpc_id, %{"callId" => call_id, "arguments" => args}) do
    case state.calls[call_id] do
      %{args: ^args, result: result} = call when result in [:authorizing, :deferred] ->
        replay_deferred(state, call_id, call, rpc_id)

      %{args: ^args, result: result} ->
        send_report_result(state.port, rpc_id, result)

      nil when map_size(state.calls) < @max_replays and is_map(args) ->
        envelope = %{"call_id" => call_id, "rpc_id" => rpc_id, "turn_id" => state.turn}
        event = {:report, state.generation, state.root, state.turn, envelope, args, state.deadline}
        put_call(state, call_id, %{args: args, result: :authorizing, rpc_ids: [rpc_id]})
        handle_callback(state.callback.(event), {:report, call_id})

      nil ->
        send_report_error(state.port, rpc_id, :invalid_report_or_call_limit)

      _ ->
        send_report_error(state.port, rpc_id, :conflicting_replay)
    end
  end

  defp execute_report(state, rpc_id, _params), do: send_report_error(state.port, rpc_id, :invalid_report)

  defp replay_deferred(state, call_id, %{rpc_ids: ids} = call, rpc_id) do
    cond do
      rpc_id in ids -> :ok
      length(ids) < 8 -> put_call(state, call_id, %{call | rpc_ids: [rpc_id | ids]})
      true -> send_report_error(state.port, rpc_id, :too_many_replays)
    end
  end

  defp put_call(state, call_id, call) do
    Process.put(@active, %{state | calls: Map.put(state.calls, call_id, call)})
    :ok
  end

  defp request_metadata(state, ids) do
    lookups =
      Enum.reduce(ids, state.lookups, fn id, acc ->
        rpc_id = "symphony-thread-" <> WorkflowReporting.id()
        rpc(state.port, %{"id" => rpc_id, "method" => "thread/read", "params" => %{"threadId" => id, "includeTurns" => false}})
        Map.put(acc, rpc_id, id)
      end)

    Process.put(@active, %{state | lookups: lookups})
    :ok
  end

  defp specialist_metadata(thread) do
    metadata = Map.take(thread, ~w(id parentThreadId agentRole status))

    case thread["source"] do
      %{"subAgent" => %{"thread_spawn" => %{} = spawn}} ->
        source = %{"subAgent" => %{"thread_spawn" => Map.take(spawn, ~w(parent_thread_id agent_role))}}
        Map.put(metadata, "source", source)

      _ ->
        metadata
    end
  end

  defp with_report_hint(%{"type" => "stage_finish"}, {:error, :invalid_report}) do
    hint =
      "Copy occurrence_id from the stage_enter result text. Omit stage. " <>
        "For completed or skipped, send only type, occurrence_id, and outcome. " <>
        "For failed, interrupted, or blocked, give a short public reason and next_action when known. " <>
        "Use one plain-text line per field. A new failed or blocked stage requires a reason. Use blocked for a missing prerequisite."

    {:error, :invalid_report, hint}
  end

  defp with_report_hint(_args, result), do: result

  defp valid_rpc_id?(id), do: is_integer(id) or (is_binary(id) and byte_size(id) in 1..128)

  defp send_report_error(port, id, reason) do
    if valid_rpc_id?(id), do: send_report_result(port, id, {:error, reason})
  end

  defp send_report_result(port, id, {:ok, result}) do
    rpc(port, %{"id" => id, "result" => %{"success" => true, "contentItems" => [%{"type" => "inputText", "text" => Jason.encode!(result)}]}})
  end

  defp send_report_result(port, id, {:error, reason, hint}) do
    send_report_failure(port, id, %{"error" => reason, "hint" => hint})
  end

  defp send_report_result(port, id, {:error, reason}) do
    send_report_failure(port, id, %{"error" => reason})
  end

  defp send_report_failure(port, id, details) do
    rpc(port, %{"id" => id, "result" => %{"success" => false, "contentItems" => [%{"type" => "inputText", "text" => Jason.encode!(details)}]}})
  end

  defp rpc(port, payload), do: Port.command(port, Jason.encode!(payload) <> "\n")
end
