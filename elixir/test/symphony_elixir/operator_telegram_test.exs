defmodule SymphonyElixir.OperatorTelegramTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{OperatorBoard, OperatorRequest, OperatorScope, OperatorState}
  alias SymphonyElixir.{OperatorTelegram, PathSafety, RunHistory}

  @token "123456:fixture_token_abcdefghijklmnopqrstuvwxyz"

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-telegram-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: root, tracker_kind: "memory", server_port: 0)
    original = :sys.get_state(Orchestrator)

    on_exit(fn ->
      :sys.replace_state(Orchestrator, fn _ -> original end)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  test "completion sends once to the paired chat and distinguishes a missing pairing, rejection and lost response", context do
    bot = start_bot(context, nil)
    scope = OperatorScope.observation_id()
    assert {:error, :telegram_unavailable} = OperatorTelegram.delivery_finished(scope, "done", :missing_delivery_bot)
    assert {:error, :unpaired} = OperatorTelegram.delivery_finished(scope, "done", bot)

    lost =
      spawn(fn ->
        receive do
          _ -> exit(:response_lost)
        end
      end)

    assert {:error, :delivery_unconfirmed} = OperatorTelegram.delivery_finished(scope, "done", lost)
    credentials = %{"token" => @token, "username" => "fixture_bot", "chat_id" => 7, "user_id" => 7}
    :sys.replace_state(bot, &%{&1 | credentials: credentials})

    responses = [
      {{:ok, %{"message_id" => 55}}, {:ok, 55}},
      {{:error, :telegram_rejected}, {:error, :telegram_rejected}},
      {{:error, :timeout}, {:error, :delivery_unconfirmed}}
    ]

    for {response, expected} <- responses do
      request = fn _, "sendMessage", %{"chat_id" => 7, "text" => "done"} -> response end
      :sys.replace_state(bot, &%{&1 | request: request})
      assert OperatorTelegram.delivery_finished(scope, "done", bot) == expected
    end

    assert {:error, :scope_unavailable} = OperatorTelegram.delivery_finished("another-scope", "done", bot)
  end

  test "a shared receiver reads only the enrolled local inbox and keeps Telegram sends scoped", context do
    path = Path.join(context.root, "inbox.sock")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, String.to_charlist(path)}, active: false, packet: :line])
    on_exit(fn -> :gen_tcp.close(listener) end)
    bot = start_bot(context, %{"shared_bot_token" => @token, "username" => "factory_fixture_bot", "chat_id" => 7, "user_id" => 7, "shared_receiver" => path})
    {:ok, peer} = :gen_tcp.accept(listener, 3_000)
    {:ok, frame} = :gen_tcp.recv(peer, 0, 2_000)
    assert Jason.decode!(frame) == %{"source" => Path.join(context.root, "telegram.json"), "bot_id" => "123456", "offset" => nil}
    :ok = :gen_tcp.send(peer, [Jason.encode!(%{"updates" => [%{"update_id" => 41, "message" => message("/help", 7, 7)}]}), "\n"])
    :gen_tcp.close(peer)
    assert_receive {:api, "sendMessage", %{"chat_id" => 7}}, 2_000
    assert :sys.get_state(bot).offset == 42
    assert :ok = OperatorTelegram.test_question(bot)
    assert_receive {:api, "sendMessage", %{"reply_markup" => %{"inline_keyboard" => [[button | _]]}}}
    assert String.starts_with?(button["callback_data"], "test_accept:")
    refute_received {:telegram_poll, _}
  end

  test "a shared pairing cannot be replaced by dashboard renewal", context do
    credentials = %{"shared_bot_token" => @token, "username" => "local_bot", "chat_id" => 7, "user_id" => 7, "shared_receiver" => "invalid"}
    bot = start_bot(context, credentials)
    assert {:error, :shared_pairing} = OperatorTelegram.renew_pairing(bot)
    saved = context.root |> Path.join("telegram.json") |> File.read!() |> Jason.decode!()
    assert saved == credentials
    assert %{status: "connected", shared: true, pairing_url: nil} = OperatorTelegram.snapshot(bot)
    refute_received {:telegram_poll, _}
  end

  test "a file with a shared token and missing routing is never a usable credential", context do
    bot = start_bot(context, %{"username" => "local_bot", "shared_bot_token" => @token})
    assert OperatorTelegram.snapshot(bot).status == "not connected"
    refute_received {:telegram_poll, _}
  end

  test "managed Telegram scopes polls and binds the sent message in the shared relay", context do
    source = Path.join(context.root, "global-telegram.json")
    relay = Path.join(context.root, "managed.sock")
    vars = ~w(SYMPHONY_MANAGER_AUTHORITY SYMPHONY_MANAGER_TELEGRAM_FILE SYMPHONY_PROJECT_ID)
    old = Enum.map(vars, &{&1, System.get_env(&1)})
    on_exit(fn -> Enum.each(old, fn {name, value} -> restore_env(name, value) end) end)

    System.put_env(%{
      "SYMPHONY_MANAGER_AUTHORITY" => Path.join(context.root, "authority.json"),
      "SYMPHONY_MANAGER_TELEGRAM_FILE" => source,
      "SYMPHONY_PROJECT_ID" => "fixture-one"
    })

    :ok = OperatorState.save(source, %{"shared_bot_token" => @token, "shared_receiver" => relay, "username" => "fixture_bot", "chat_id" => 7, "user_id" => 7})
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, String.to_charlist(relay)}, active: false, packet: :line])
    parent = self()
    Task.start_link(fn -> fixture_relay(listener, parent, :legacy) end)
    bot = start_bot(context, :profile_default)

    assert_receive {:managed_relay, %{"source" => ^source, "project" => "fixture-one", "bot_id" => "123456", "project_offset" => nil} = poll},
                   2_000

    refute Map.has_key?(poll, "offset")
    eventually(fn -> OperatorTelegram.snapshot(bot).error != nil end)
    refute_received {:api, "sendMessage", _}
    assert {:error, :externally_managed} = OperatorTelegram.renew_pairing(bot)
    assert :ok = OperatorTelegram.test_question(bot)
    assert_receive {:api, "sendMessage", %{"reply_markup" => %{"inline_keyboard" => [buttons]}}}
    assert Enum.all?(buttons, &String.starts_with?(&1["callback_data"], "sm:"))
    assert_receive {:managed_relay, %{"action" => "bind", "project" => "fixture-one", "message_id" => id, "request_id" => request_id}}
    assert is_integer(id)
    assert is_binary(request_id)
    owner = owner_view(:written)
    owner = %{owner | address: Map.merge(owner.address, %{"request_id" => "original-request", "attempt_id" => "original-run"})}
    show_owner_requests(bot, %{owner.issue_id => owner})
    assert_receive {:api, "sendMessage", %{"reply_markup" => %{"force_reply" => true}}}
    assert_receive {:managed_relay, %{"action" => "bind", "project" => "fixture-one", "request_id" => "original-request", "attempt_id" => "original-run", "request_revision" => "exact"}}
    assert {:ok, _} = OperatorTelegram.delivery_finished(OperatorScope.observation_id(), "Completed", bot)
    :gen_tcp.close(listener)

    capture_log(fn ->
      assert {:error, :test_question_failed} = OperatorTelegram.test_question(bot)
    end)
  end

  test "a restarted managed bot saves the original replies before acknowledging their inbox IDs", context do
    prepare_bound_replies(context)
    relay = Path.join(context.root, "managed.sock")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, String.to_charlist(relay)}, active: false, packet: :line])
    on_exit(fn -> :gen_tcp.close(listener) end)
    parent = self()
    inbox = start_supervised!({Agent, fn -> [] end})
    Task.start_link(fn -> fixture_relay(listener, parent, {:inbox, inbox}) end)
    pairing = %{"shared_bot_token" => @token, "shared_receiver" => relay, "username" => "fixture_bot", "chat_id" => 7, "user_id" => 7}
    operator_file = Path.join(context.root, "operator.json")
    operator = open_fixture_requests()
    :ok = OperatorState.save(operator_file, operator)

    reader = fn ->
      with {:ok, current} <- OperatorState.load(operator_file), do: {:ok, OperatorRequest.view(current)}
    end

    reply = fn params ->
      send(parent, {:reply_attempt, params})

      with {:ok, current} <- OperatorState.load(operator_file),
           {:ok, next, _request} <- OperatorRequest.submit(current, params, :telegram),
           :ok <- OperatorState.save(operator_file, next) do
        if params["address"]["issue_id"] == "numbered", do: {:error, :operator_call_unconfirmed}, else: {:ok, :recorded}
      end
    end

    bot = start_bot(context, pairing, owner_requests: reader, reply_owner: reply)
    assert_receive {:managed_relay, %{"action" => "bind", "request_id" => "numbered"} = numbered}, 2_000
    assert_receive {:managed_relay, %{"action" => "bind", "request_id" => "written"} = written}, 2_000
    pid = Process.whereis(bot)
    :ok = stop_supervised(OperatorTelegram)
    refute Process.alive?(pid)

    recovered =
      Enum.reduce(["numbered", "written"], operator, fn id, current ->
        {:ok, next, _} = OperatorRequest.hold(current, id, "Worker exited")
        next
      end)

    :ok = OperatorState.save(operator_file, recovered)
    answer = callback("owner_2:" <> numbered["nonce"], numbered["message_id"], 7, 7)
    first = %{"update_id" => 41, "callback_query" => answer, "symphony_owner_binding" => numbered}
    note = written_reply(written["message_id"], "Use the saved plan.", 7)
    second = %{"update_id" => 42, "message" => note, "symphony_owner_binding" => written}
    invalid_choice = put_in(first["callback_query"]["data"], "owner_9:" <> numbered["nonce"])
    Agent.update(inbox, fn _ -> [%{invalid_choice | "update_id" => 40}, first, second] end)
    bot = start_bot(context, pairing, owner_requests: reader, reply_owner: reply)

    assert_receive {:reply_attempt, %{"answer" => "9"}}, 2_000
    assert_receive {:api, "answerCallbackQuery", %{"text" => "Expired or changed checkpoint. Send /status for fresh buttons."}}
    assert_receive {:reply_attempt, %{"address" => %{"attempt_id" => "original-numbered", "issue_id" => "numbered"}, "answer" => "2"}}, 2_000
    eventually(fn -> is_binary(OperatorTelegram.snapshot(bot).error) end)
    assert :sys.get_state(bot).offset == 41
    refute_received {:api, "answerCallbackQuery", _}
    send(bot, :poll)
    assert_receive {:reply_attempt, %{"address" => %{"attempt_id" => "original-written", "issue_id" => "written"}, "answer" => "Use the saved plan."}}, 2_000
    eventually(fn -> :sys.get_state(bot).offset == 43 end)
    assert_receive {:api, "answerCallbackQuery", %{"text" => "This question has a saved answer. Send /status to review it."}}
    refute_received {:reply_attempt, _}
    assert {:ok, requests} = reader.()
    assert %{receipt: %{answer: "2", source: "telegram"}} = requests["numbered"]
    assert %{receipt: %{answer: "Use the saved plan.", source: "telegram"}} = requests["written"]

    invalid_sender = put_in(first["callback_query"]["from"], %{"id" => 8})
    stale_numbered = put_in(first["symphony_owner_binding"]["request_revision"], "superseded")
    stale_written = put_in(second["symphony_owner_binding"]["expires"], 1)
    incomplete = Map.delete(first, "callback_query")
    replies = [invalid_sender, stale_numbered, stale_written, incomplete]
    Agent.update(inbox, fn _ -> Enum.zip_with(replies, 43..46, fn frame, id -> %{frame | "update_id" => id} end) end)
    send(bot, :poll)
    eventually(fn -> :sys.get_state(bot).offset == 47 end)
    assert_receive {:api, "answerCallbackQuery", %{"text" => "Expired or changed checkpoint. Send /status for fresh buttons."}}
    assert_receive {:api, "sendMessage", %{"text" => "That question changed or expired. Send /status for the current question."}}
    refute_received {:reply_attempt, _}

    :sys.replace_state(bot, &%{&1 | owner_requests: fn -> {:error, :unavailable} end})
    Agent.update(inbox, fn _ -> [%{second | "update_id" => 47}] end)
    send(bot, :poll)
    eventually(fn -> is_binary(OperatorTelegram.snapshot(bot).error) end)
    assert :sys.get_state(bot).offset == 47

    closed = Map.update!(requests, "written", &%{&1 | receipt: nil, answer_allowed: false})
    :sys.replace_state(bot, &%{&1 | owner_requests: fn -> {:ok, closed} end})
    send(bot, :poll)
    eventually(fn -> :sys.get_state(bot).offset == 48 end)
    assert_receive {:api, "sendMessage", %{"text" => "That question changed or expired. Send /status for the current question."}}
    refute_received {:reply_attempt, _}
  end

  defp prepare_bound_replies(context) do
    variables = ~w(SYMPHONY_MANAGER_AUTHORITY SYMPHONY_PROJECT_ID)
    previous = Enum.map(variables, &{&1, System.get_env(&1)})
    on_exit(fn -> Enum.each(previous, fn {key, value} -> restore_env(key, value) end) end)
    System.put_env(%{"SYMPHONY_MANAGER_AUTHORITY" => Path.join(context.root, "authority.json"), "SYMPHONY_PROJECT_ID" => "fixture-one"})
  end

  defp open_fixture_requests do
    Enum.reduce([{"numbered", "ENG-10"}, {"written", "ENG-11"}], OperatorState.default(), fn {kind, identifier}, operator ->
      binding = %{
        "project_id" => "fixture-one",
        "issue_id" => kind,
        "identifier" => identifier,
        "workspace" => "/workspace/fixture",
        "workflow_id" => "workflow",
        "definition_id" => "definition",
        "attempt_id" => "original-" <> kind,
        "port_id" => "port",
        "thread_id" => "root",
        "turn_id" => "turn"
      }

      request = %{"kind" => kind, "request_id" => kind, "revision" => "revision-1", "occurrence_id" => "occurrence", "question" => "What should we do?"}

      options = [
        %{"number" => 1, "label" => "Proceed", "description" => "Use the first plan."},
        %{"number" => 2, "label" => "Review", "description" => "Use the second plan."}
      ]

      request = if kind == "numbered", do: Map.merge(request, %{"options" => options, "recommendation" => 2}), else: request
      assert {:ok, next, _} = OperatorRequest.open(operator, binding, request, %{"call_id" => "item", "rpc_id" => 24, "turn_id" => "turn"})
      next
    end)
  end

  defp fixture_relay(listener, parent, version) do
    case :gen_tcp.accept(listener) do
      {:ok, peer} ->
        {:ok, body} = :gen_tcp.recv(peer, 0, 1_000)
        frame = Jason.decode!(body)
        send(parent, {:managed_relay, frame})

        reply =
          cond do
            frame["action"] == "bind" -> %{"ok" => true}
            version == :legacy -> %{"updates" => [%{"update_id" => 50, "message" => message("/help", 7, 7)}]}
            true -> %{"project" => frame["project"], "updates" => fixture_updates(version, frame["project_offset"])}
          end

        :gen_tcp.send(peer, Jason.encode!(reply) <> "\n")
        :gen_tcp.close(peer)
        fixture_relay(listener, parent, if(version == :legacy, do: :managed, else: version))

      {:error, :closed} ->
        :ok
    end
  end

  defp fixture_updates({:inbox, inbox}, offset), do: Agent.get(inbox, fn updates -> Enum.filter(updates, &(&1["update_id"] >= (offset || 0))) end)
  defp fixture_updates(_version, _offset), do: []

  test "an invalid shared receiver leaves the workflow paired without starting a direct poll", context do
    bot = start_bot(context, %{"token" => @token, "username" => "factory_fixture_bot", "chat_id" => 7, "user_id" => 7, "shared_receiver" => false})
    eventually(fn -> OperatorTelegram.snapshot(bot).error != nil end)
    assert OperatorTelegram.snapshot(bot).status == "connected"
    refute_received {:telegram_poll, _}
  end

  test "setup stores a private token and pairing accepts only the one-time private link", context do
    bot = start_bot(context, nil)
    assert OperatorTelegram.snapshot(bot).status == "not connected"
    assert {:error, :pairing_unavailable} = OperatorTelegram.renew_pairing(bot)
    GenServer.cast(bot, {:decision_operation, OperatorScope.observation_id(), "unpaired"})
    OperatorTelegram.snapshot(bot)
    refute_received {:api, "sendMessage", _}
    assert {:error, :telegram_not_paired} = OperatorTelegram.test_question(bot)
    assert {:error, :telegram_setup_failed} = OperatorTelegram.setup(bot, "invalid")
    assert :ok = OperatorTelegram.setup(bot, @token)
    assert_receive {:api, "getMe", %{}}
    snapshot = OperatorTelegram.snapshot(bot)
    assert snapshot.status == "waiting for private pairing"
    code = snapshot.pairing_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("start")
    assert Bitwise.band(File.stat!(Path.join(context.root, "telegram.json")).mode, 0o777) == 0o600
    assert {:error, :telegram_setup_failed} = OperatorTelegram.setup(bot, @token)

    push(bot, [%{"update_id" => 1, "message" => message("/start wrong", 7, 7)}])
    refute OperatorTelegram.snapshot(bot).status == "connected"
    push(bot, [%{"update_id" => 2, "message" => message("/start " <> code, 7, 8)}])
    refute OperatorTelegram.snapshot(bot).status == "connected"
    push(bot, [%{"update_id" => 3, "message" => message("/start " <> code, 7, 7)}])
    assert_receive {:api, "sendMessage", %{"chat_id" => 7, "text" => text}}
    assert text =~ "Connected"
    assert OperatorTelegram.snapshot(bot).status == "connected"
    assert OperatorTelegram.snapshot(bot).pairing_url == nil
    refute File.read!(Path.join(context.root, "telegram.json")) =~ "pair_code"
    assert :ok = OperatorTelegram.renew_pairing(bot)
    assert OperatorTelegram.snapshot(bot).status == "waiting for private pairing"
    push(bot, [%{"update_id" => 4, "message" => message("/start " <> code, 7, 7)}])
    assert OperatorTelegram.snapshot(bot).status == "waiting for private pairing"
  end

  test "renewing an expired pairing invalidates the old code", context do
    credentials = %{"token" => @token, "username" => "factory_fixture_bot", "pair_code" => "old", "pair_expires" => 0}
    bot = start_bot(context, credentials)
    assert :ok = OperatorTelegram.renew_pairing(bot)
    refute OperatorTelegram.snapshot(bot).pairing_url =~ "start=old"
    push(bot, [%{"update_id" => 1, "message" => message("/start old", 7, 7)}])
    assert OperatorTelegram.snapshot(bot).status == "waiting for private pairing"
  end

  test "a raw tracker reload hides the original pairing link and fences late private messages", context do
    scope_a = raw_scope(context, "project-a")
    bot = start_bot(context, nil)
    assert :ok = OperatorTelegram.setup(bot, @token, scope_a)
    assert_receive {:api, "getMe", %{}}
    snapshot = OperatorTelegram.snapshot(bot, scope_a)
    code = snapshot.pairing_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("start")
    poll = next_poll()

    scope_b = raw_scope(context, "project-b")
    assert scope_a != scope_b
    assert %{status: "unavailable", pairing_url: nil} = OperatorTelegram.snapshot(bot, scope_a)
    assert %{status: "unavailable", pairing_url: nil} = OperatorTelegram.snapshot(bot, scope_b)
    assert {:error, :scope_unavailable} = OperatorTelegram.setup(bot, @token, scope_b)
    assert {:error, :scope_unavailable} = OperatorTelegram.renew_pairing(bot, scope_b)
    assert {:error, :scope_unavailable} = OperatorTelegram.test_question(bot, scope_b)

    # Complete the poll that was issued under A after B became current.
    send(poll, {:updates, [%{"update_id" => 1, "message" => message("/start " <> code, 7, 7)}]})
    eventually(fn -> :sys.get_state(bot).offset == 2 end)
    refute_received {:api, "sendMessage", _}
    path = Path.join(context.root, "telegram.json")
    assert %{"pair_code" => ^code} = path |> File.read!() |> Jason.decode!()

    assert ^scope_a = raw_scope(context, "project-a")
    assert OperatorTelegram.snapshot(bot, scope_a).pairing_url == snapshot.pairing_url
    assert {:error, :scope_unavailable} = OperatorTelegram.renew_pairing(bot, scope_b)
    send(Process.whereis(bot), :poll)
    command(bot, 2, "/start " <> code)
    assert_receive {:api, "sendMessage", %{"text" => "Connected to " <> _}}
    assert OperatorTelegram.snapshot(bot, scope_a).status == "connected"
  end

  test "queued tracker notifications and a checkpoint click cannot cross a raw scope change", context do
    scope_a = raw_scope(context, "project-a")
    parent = self()
    item = board_item()
    start_board(item)

    bot =
      start_bot(context, paired(),
        name: OperatorTelegram,
        operate: fn action, target ->
          send(parent, {:operator_called, action, target})
          {:ok, %{}}
        end
      )

    assert :ok = OperatorTelegram.notify_scoped(scope_a, [item])
    assert_receive {:api, "sendMessage", params}
    old_click = hd(choice_buttons(params))["callback_data"]
    [old_binding] = Map.values(:sys.get_state(bot).pending)
    poll = next_poll()

    :ok = :sys.suspend(bot)

    scope_b =
      try do
        assert :ok = OperatorTelegram.notify_scoped(scope_a, [%{item | title: "Original project private notification"}])
        assert :ok = OperatorTelegram.verification_finished(scope_a, item.identifier, {:ok, %{"status" => "passed"}})
        scope_b = raw_scope(context, "project-b")
        assert :ok = OperatorTelegram.notify_scoped(scope_b, [%{item | title: "Other project private notification"}])
        send(poll, {:updates, [%{"update_id" => 1, "callback_query" => callback(old_click, old_binding.message_id, 7, 7)}]})
        scope_b
      after
        :ok = :sys.resume(bot)
      end

    assert scope_b != scope_a
    eventually(fn -> :sys.get_state(bot).offset == 2 end)
    send(bot, :poll)
    assert :ok = OperatorTelegram.owner_requests_changed()
    assert %{items: [], pending: pending, poll: nil} = :sys.get_state(bot)
    assert pending == %{}
    refute_received {:operator_called, _, _}
    refute_received {:api, _, _}

    assert ^scope_a = raw_scope(context, "project-a")
    assert :ok = OperatorTelegram.notify_scoped(scope_b, [item])
    assert :ok = OperatorTelegram.verification_finished(scope_b, item.identifier, {:ok, %{"status" => "passed"}})
    assert OperatorTelegram.snapshot(bot, scope_a).status == "connected"
    assert :sys.get_state(bot).items == []
    refute_received {:api, _, _}

    send(Process.whereis(bot), :poll)
    tap(bot, 2, old_click, old_binding)
    assert_receive {:api, "answerCallbackQuery", %{"text" => "Expired or changed checkpoint." <> _}}
    refute_received {:operator_called, _, _}
    assert :ok = OperatorTelegram.notify_scoped(scope_a, [item])
    assert_receive {:api, "sendMessage", _}
  end

  test "a written owner reply requires the matching paired private message and a current binding", context do
    parent = self()
    owner = owner_view(:written)

    reply = fn params ->
      send(parent, {:owner_reply, params})
      {:ok, saved_owner(owner, "browser", "The saved browser reply")}
    end

    bot = start_bot(context, paired(), reply_owner: reply)
    show_owner_requests(bot, %{owner.issue_id => owner})
    assert_receive {:api, "sendMessage", %{"reply_markup" => %{"force_reply" => true}, "text" => full}}
    assert full =~ owner.question
    assert full =~ "8,000 UTF-8 bytes"
    {_, binding} = Enum.find(:sys.get_state(bot).pending, fn {_key, value} -> value.owner_kind == :written end)

    push(bot, [%{"update_id" => 1, "message" => written_reply(binding.message_id, "Wrong sender", 8)}])
    push(bot, [%{"update_id" => 2, "message" => written_reply(binding.message_id + 1, "Wrong message", 7)}])
    refute_receive {:owner_reply, _}, 30

    push(bot, [%{"update_id" => 3, "message" => written_reply(binding.message_id, "The exact text", 7)}])
    assert_receive {:owner_reply, %{"address" => address, "answer" => "The exact text", "source" => "telegram"}}
    assert address == owner.address
    show_owner_requests(bot, %{owner.issue_id => saved_owner(owner, "browser", "The saved browser reply")})
    assert_receive {:api, "sendMessage", %{"text" => accepted}}
    assert accepted =~ "Answer saved via the browser"
    assert accepted =~ "The saved browser reply"
    assert accepted =~ "Waiting for the worker"

    push(bot, [%{"update_id" => 4, "message" => written_reply(binding.message_id, "Replay", 7)}])
    refute_receive {:owner_reply, _}, 30
  end

  test "numbered owner buttons use the exact request revision and invalidation survives re-pairing", context do
    parent = self()
    owner = owner_view(:numbered)

    reply = fn params ->
      send(parent, {:owner_reply, params})
      {:ok, %{saved_owner(owner, "telegram", "2") | delivery: :held}}
    end

    bot = start_bot(context, paired(), reply_owner: reply)
    show_owner_requests(bot, %{owner.issue_id => owner})
    assert_receive {:api, "sendMessage", params}
    assert params["text"] =~ "Recommended: Option 2"
    assert params["text"] =~ "Do the second thing."
    callback_data = Enum.at(choice_buttons(params), 1)["callback_data"]
    [{_, binding}] = Enum.to_list(:sys.get_state(bot).pending)

    assert :ok = OperatorTelegram.renew_pairing(bot)
    %{pairing_url: url} = OperatorTelegram.snapshot(bot)
    code = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("start")
    command(bot, 1, "/start " <> code)
    assert_receive {:api, "sendMessage", %{"text" => "Connected" <> _suffix}}
    tap(bot, 2, callback_data, binding)
    assert_receive {:api, "answerCallbackQuery", %{"text" => "Expired" <> _suffix}}
    refute_receive {:owner_reply, _}, 30

    show_owner_requests(bot, %{owner.issue_id => owner})
    assert_receive {:api, "sendMessage", current}
    [{_, current_binding}] = Enum.to_list(:sys.get_state(bot).pending)
    tap(bot, 3, Enum.at(choice_buttons(current), 1)["callback_data"], current_binding)
    assert_receive {:owner_reply, %{"answer" => "2", "source" => "telegram"}}
    show_owner_requests(bot, %{owner.issue_id => %{saved_owner(owner, "telegram", "2") | delivery: :held}})
    assert_receive {:api, "sendMessage", %{"text" => answer}}
    assert answer =~ "Option 2: Second choice"
    assert answer =~ "Waiting for the next run."

    saved = saved_owner(owner, "telegram", "2")
    show_owner_requests(bot, %{owner.issue_id => %{saved | status: :queued, delivery: :held}})
    assert_receive {:api, "sendMessage", %{"text" => queued}}
    assert queued =~ "The next run is queued."
    show_owner_requests(bot, %{owner.issue_id => %{saved | status: :acknowledged, delivery: :acknowledged}})
    assert_receive {:api, "sendMessage", %{"text" => acknowledged}}
    assert acknowledged =~ "The worker acknowledged the reply."
  end

  test "a watched Workpad displays the confirmed winning channel and offers original recovery when uncertain", context do
    bot = start_bot(context, paired())
    owner = owner_view(:numbered)

    result = %{
      operation_id: "4d976dfa-0b38-4036-8eb5-74f0023d637c",
      identifier: owner.identifier,
      options: owner.options,
      status: :unconfirmed,
      receipt: nil,
      workpad: :pending,
      queue: :not_queued,
      reason: :answer_receipt_unconfirmed,
      pending_step: :receipt
    }

    show_legacy_operation(bot, result)
    OperatorTelegram.snapshot(bot)
    refute_receive {:api, "sendMessage", _}, 30
    :sys.replace_state(bot, &%{&1 | legacy_watched: MapSet.new([result.operation_id])})
    show_legacy_operation(bot, result)
    assert_receive {:api, "sendMessage", %{"text" => text} = prompt}
    assert text =~ "Answer status unconfirmed"
    [check] = choice_buttons(prompt)
    assert check["text"] == "Check answer status"
    show_legacy_operation(bot, result)
    OperatorTelegram.snapshot(bot)
    refute_receive {:api, "sendMessage", _}, 30
    [{_, binding}] = Enum.to_list(:sys.get_state(bot).pending)
    tap(bot, 1, check["callback_data"], binding)
    assert_receive {:api, "sendMessage", %{"text" => "The answer status is unconfirmed." <> _suffix}}

    receipt = %{id: "receipt", answer: "2", source: "browser", recorded_at: "2026-11-19T02:00:00Z"}
    saved = %{result | status: :answer_saved, receipt: receipt, reason: nil}

    for {status, checkpoint, queue, pending, reason, expected} <- [
          {:answer_saved, :pending, :not_queued, :workpad, nil, "Workpad update is pending"},
          {:answer_saved, :confirmed, :pending, :queue, nil, "move to Todo is unconfirmed"},
          {:answer_saved, :confirmed, :not_queued, nil, :dependencies_pending, "Other issues still need to finish"},
          {:queued, :confirmed, :confirmed, nil, nil, "Linear confirmed Todo"},
          {:conflict, :changed, :not_queued, nil, :workpad_changed, "The Workpad changed"},
          {:conflict, :confirmed, :changed, nil, :issue_state_changed, "Linear changed after the answer"}
        ] do
      view = %{saved | status: status, workpad: checkpoint, queue: queue, pending_step: pending, reason: reason}
      show_legacy_operation(bot, view)
      assert_receive {:api, "sendMessage", %{"text" => current}}
      assert current =~ "Option 2: Second choice saved via the browser"
      assert current =~ expected
    end

    show_legacy_operation(bot, %{result | status: :conflict, reason: :answer_receipt_conflict, pending_step: nil})
    assert_receive {:api, "sendMessage", %{"text" => denied}}
    assert denied =~ "original answer could not be verified"
  end

  test "a paired Workpad button reads the winning browser receipt after its saved checkpoint changes", context do
    write_workflow_file!(Workflow.workflow_file_path(),
      workspace_root: context.root,
      tracker_endpoint: "http://127.0.0.1:27181/graphql",
      tracker_api_token: "loopback-fixture-token",
      poll_interval_ms: 600_000,
      server_port: 0
    )

    old_req = Req.default_options()
    Req.default_options(Keyword.put(old_req, :plug, &Req.Test.transport_error(&1, :closed)))
    on_exit(fn -> Req.default_options(old_req) end)
    item = decision_item(2)
    schema = Map.drop(item.decision, [:digest])
    workpad = "## Symphony Workpad\nDecision status: waiting for owner\n```symphony-decision\n#{Jason.encode!(schema)}\n```"
    assert {:ok, decision} = SymphonyElixir.OperatorDecision.parse(workpad)
    item = %{item | workpad: workpad, decision: decision}
    assert {:ok, address} = SymphonyElixir.OperatorDecision.address(item)
    start_board(item)
    bot = start_bot(context, paired())
    {params, original} = publish_decision(bot, item)
    button = hd(choice_buttons(params))["callback_data"]
    tap(bot, 1, button, original)
    assert_receive {:api, "sendMessage", %{"text" => "The answer could not be confirmed." <> _suffix}}

    command(bot, 2, "/status")
    assert_receive {:api, "sendMessage", renewed}
    current_button = hd(choice_buttons(renewed))["callback_data"]
    [{_, current}] = Enum.to_list(:sys.get_state(bot).pending)

    saved = confirmed_legacy_entry(item, address)

    :sys.replace_state(Orchestrator, fn state ->
      %{state | operator: Map.put(state.operator, :decision_operations, %{address["operation_id"] => saved})}
    end)

    assert {:ok, %{status: :queued}} = SymphonyElixir.OperatorDecision.operation(address["operation_id"])

    resolved = %{item | decision: nil, decision_status: "resolved", attention: false, workpad: "## Symphony Workpad\nDecision status: resolved"}
    :sys.replace_state(OperatorBoard, &%{&1 | issues: [resolved]})
    tap(bot, 3, current_button, current)
    assert_receive {:api, "sendMessage", %{"text" => confirmed}}
    assert confirmed =~ "Option 2: Verified email saved via the browser"
    assert confirmed =~ "Linear confirmed Todo"

    command(bot, 4, "/status")
    assert_receive {:api, "sendMessage", %{"text" => "DEMO-177 · Option 2: " <> status}}
    assert status =~ "Verified email saved via the browser"

    :sys.replace_state(OperatorBoard, &%{&1 | issues: [item]})
    command(bot, 5, "/status")
    assert_receive {:api, "sendMessage", %{"text" => "DEMO-177 · Option 2: " <> restored}}
    assert restored =~ "Verified email saved via the browser"
    assert :sys.get_state(bot).pending == %{}
  end

  test "a failed legacy notification can be retried without duplicating or consuming its operation", context do
    bot = start_bot(context, paired(), send_result: fn _ -> {:error, :offline} end)

    result = %{
      operation_id: "4d976dfa-0b38-4036-8eb5-74f0023d637c",
      identifier: "ENG-8",
      options: [],
      status: :unconfirmed,
      receipt: nil,
      workpad: :pending,
      queue: :not_queued,
      reason: :answer_receipt_unconfirmed,
      pending_step: :receipt
    }

    :sys.replace_state(bot, fn state ->
      %{state | legacy_watched: MapSet.new([result.operation_id]), owner_requests: fn -> {:error, :offline} end, legacy_operation: fn _id -> {:error, :decision_operation_not_found} end}
    end)

    GenServer.cast(bot, :owner_requests_changed)
    GenServer.cast(bot, {:decision_operation, OperatorScope.observation_id(), result.operation_id})
    OperatorTelegram.snapshot(bot)
    refute_received {:api, "sendMessage", _}

    show_legacy_operation(bot, result)
    assert_receive {:api, "sendMessage", %{"reply_markup" => _}}
    assert :sys.get_state(bot).pending == %{}
    assert :sys.get_state(bot).legacy_seen == %{}

    saved = %{result | status: :answer_saved, pending_step: nil, receipt: %{answer: "2", source: "browser"}}
    show_legacy_operation(bot, saved)
    assert_receive {:api, "sendMessage", %{"text" => received}}
    assert received =~ "Option 2 saved via the browser"
    assert :sys.get_state(bot).legacy_seen == %{}
  end

  test "an unavailable or oversized native question leaves Telegram controls off", context do
    bot = start_bot(context, paired())
    owner = %{owner_view(:numbered) | question: String.duplicate("💬", 2_500)}
    assert :ok = OperatorTelegram.owner_requests_changed()
    show_owner_requests(bot, %{owner.issue_id => owner})
    assert_receive {:api, "sendMessage", %{"text" => text} = message}
    assert text =~ "Open the local dashboard"
    refute Map.has_key?(message, "reply_markup")
    show_owner_requests(bot, %{owner.issue_id => %{owner | status: :held, answer_allowed: false}})
    OperatorTelegram.snapshot(bot)
    refute_receive {:api, "sendMessage", _}, 30
    assert :sys.get_state(bot).pending == %{}
  end

  test "Telegram retries a failed request notification and reports a stale bound answer", context do
    attempt = :counters.new(1, [])
    owner = owner_view(:numbered)

    send_result = fn _params ->
      :counters.add(attempt, 1, 1)
      if :counters.get(attempt, 1) == 1, do: {:error, :offline}, else: {:ok, %{"message_id" => 98}}
    end

    bot = start_bot(context, paired(), send_result: send_result)
    show_owner_requests(bot, %{owner.issue_id => owner})
    assert_receive {:api, "sendMessage", _}
    assert OperatorTelegram.snapshot(bot).status == "connected"
    assert :sys.get_state(bot).pending == %{}

    show_owner_requests(bot, %{owner.issue_id => owner})
    assert_receive {:api, "sendMessage", params}
    [{_, binding}] = Enum.to_list(:sys.get_state(bot).pending)
    show_owner_requests(bot, %{owner.issue_id => owner})
    OperatorTelegram.snapshot(bot)
    refute_receive {:api, "sendMessage", _}, 30

    tap(bot, 1, hd(choice_buttons(params))["callback_data"], binding)
    assert_receive {:api, "sendMessage", %{"text" => "The reply could not be saved." <> _suffix}}
  end

  test "a delayed reply result cannot overwrite a newer worker acknowledgement", context do
    parent = self()
    owner = owner_view(:numbered)
    saved = saved_owner(owner, "telegram", "1")

    reply = fn _params ->
      send(parent, {:reply_in_progress, self()})

      receive do
        :return_old_save -> {:ok, saved}
      end
    end

    bot = start_bot(context, paired(), reply_owner: reply)
    show_owner_requests(bot, %{owner.issue_id => owner})
    assert_receive {:api, "sendMessage", params}
    [{_, binding}] = Enum.to_list(:sys.get_state(bot).pending)
    tap(bot, 1, hd(choice_buttons(params))["callback_data"], binding)
    assert_receive {:reply_in_progress, caller}
    cast_board(bot, [decision_item(2)])
    assert_receive {:api, "sendMessage", %{"text" => another_issue}}
    assert another_issue =~ "Which account policy"

    acknowledged = %{saved | status: :acknowledged, delivery: :acknowledged}
    show_owner_requests(bot, %{owner.issue_id => acknowledged})
    assert_receive {:api, "sendMessage", %{"text" => text}}
    assert text =~ "The worker acknowledged the reply."

    send(caller, :return_old_save)
    eventually(fn -> :sys.get_state(bot).decisions == %{} end)
    refute_receive {:api, "sendMessage", _}, 30
  end

  test "an interrupted native answer reports uncertainty and keeps its request available", context do
    owner = owner_view(:numbered)
    bot = start_bot(context, paired(), reply_owner: fn _ -> {:error, :operator_call_unconfirmed} end)
    show_owner_requests(bot, %{owner.issue_id => owner})
    assert_receive {:api, "sendMessage", params}
    [{_, binding}] = Enum.to_list(:sys.get_state(bot).pending)
    tap(bot, 1, hd(choice_buttons(params))["callback_data"], binding)
    assert_receive {:api, "sendMessage", %{"text" => "The reply status is unconfirmed." <> _}}
    assert map_size(:sys.get_state(bot).pending) == 1
  end

  test "Telegram fixture endpoint requires a private matching loopback runtime and a fixture token", %{root: path} do
    {:ok, root} = PathSafety.canonicalize(path)
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: root, tracker_kind: "memory", tracker_endpoint: "http://127.0.0.1:27100/graphql")
    File.chmod!(root, 0o700)
    endpoint_var = "SYMPHONY_TEST_TELEGRAM_ENDPOINT"
    state_var = "SYMPHONY_TEST_TELEGRAM_STATE_ROOT"
    previous_env = Map.new([endpoint_var, state_var], &{&1, System.get_env(&1)})
    previous_req = Req.default_options()

    on_exit(fn ->
      Enum.each(previous_env, fn {key, value} -> restore_env(key, value) end)
      Req.default_options(previous_req)
    end)

    System.put_env(endpoint_var, "http://127.0.0.1:27101")
    System.put_env(state_var, root)
    token = "123456:symphony-fixture-test-token"

    Req.default_options(
      Keyword.put(previous_req, :plug, fn conn ->
        assert conn.host == "127.0.0.1"
        assert conn.request_path == "/bot#{token}/getMe"
        Req.Test.json(conn, %{"ok" => true, "result" => %{"username" => "fixture"}})
      end)
    )

    assert {:ok, %{"username" => "fixture"}} = OperatorTelegram.request(token, "getMe", %{})
    assert {:error, :telegram_request_failed} = OperatorTelegram.request(@token, "getMe", %{})
    System.put_env(state_var, root <> "/wrong")
    assert {:error, :telegram_request_failed} = OperatorTelegram.request(token, "getMe", %{})
    System.put_env(endpoint_var, "https://somewhere.invalid")
    assert {:error, :telegram_request_failed} = OperatorTelegram.request(token, "getMe", %{})
  end

  test "a restarted bot reloads its saved private pairing without setup", context do
    bot = start_bot(context, paired())
    assert OperatorTelegram.snapshot(bot).status == "connected"
    path = Path.join(context.root, "telegram.json")
    saved = File.read!(path)

    stop_supervised!(OperatorTelegram)
    restarted = start_bot(context, :existing)

    assert OperatorTelegram.snapshot(restarted) == %{status: "connected", pairing_url: nil, error: nil, last_test: nil}
    assert File.read!(path) == saved
    refute_receive {:api, "getMe", _}, 20
  end

  test "help lists the commands for the paired chat", context do
    bot = start_bot(context, paired())
    push(bot, [%{"update_id" => 1, "message" => message("/help", 99, 99)}])
    refute_received {:api, "sendMessage", _}

    push(bot, [%{"update_id" => 2, "message" => message("/help", 7, 7)}])
    assert_receive {:api, "sendMessage", %{"chat_id" => 7, "text" => text}}
    assert text =~ "/progress\nSee what the factory is working on"
    assert text =~ "/progress DEMO-179\nCheck one issue"
    assert text =~ "/status\nSee problems that need your attention"
    assert text =~ "/intake\nCheck whether new work can start"
    assert text =~ "/test\nTry the answer buttons"
    assert text =~ "/help\nShow this list of commands"
    assert text =~ "/start\nConnect your private chat using the pairing link"
  end

  test "progress sends the issue context and saved activity without raw worker data", context do
    item =
      board_item()
      |> Map.merge(%{
        state: "In Progress",
        attention: false,
        title: "Create a demo account",
        milestone: %{name: "Open the inventory workspace"},
        stage: "Testing account registration",
        next_action: "Check whether a workspace owner can create an account."
      })

    start_board(item)
    {:ok, history_path} = PathSafety.canonicalize(Path.join(context.root, "history"))
    start_supervised!({RunHistory, path: history_path})
    {:ok, run_id} = RunHistory.start_run(item)
    :ok = RunHistory.record(run_id, %{event: :turn_completed})

    entry = running_entry(item, :memory)

    :sys.replace_state(Orchestrator, &%{&1 | running: %{item.id => entry}})
    bot = start_bot(context, paired())

    push(bot, [%{"update_id" => 1, "message" => message("/progress", 99, 99)}])
    refute_received {:api, "sendMessage", _}

    for {command, id} <- Enum.with_index(["/progress", "/progress demo-177"], 2) do
      push(bot, [%{"update_id" => id, "message" => message(command, 7, 7)}])
      assert_receive {:api, "sendMessage", %{"chat_id" => 7, "text" => text}}
      assert text =~ "Software Factory progress"
      assert text =~ "DEMO-177 · Create a demo account"
      assert text =~ "Open the inventory workspace"
      assert text =~ "A worker has been running for 5m"
      assert text =~ "Latest activity\nTurn completed"
      assert text =~ "Last saved stage\nTesting account registration"
      assert text =~ "Next saved step\nCheck whether a workspace owner can create an account."
      refute text =~ "private worker payload"
    end

    assert Orchestrator.snapshot().running |> Enum.map(& &1.identifier) == [item.identifier]
    assert :sys.get_state(bot).pending == %{}
  end

  test "progress reads current-scope history if raw projects reuse the issue ID", context do
    scope_a = raw_scope(context, "project-a")
    scope_b = raw_scope(context, "project-b")
    item = %{board_item() | attention: false}
    {:ok, history_path} = PathSafety.canonicalize(Path.join(context.root, "history"))
    start_supervised!({RunHistory, path: history_path})
    {:ok, run_a} = RunHistory.start_run(item, scope_id: scope_a)
    :ok = RunHistory.record(run_a, %{event: :turn_completed})
    {:ok, _run_b} = RunHistory.start_run(item, scope_id: scope_b)
    assert ^scope_a = raw_scope(context, "project-a")

    start_board(item)
    :sys.replace_state(Orchestrator, &%{&1 | running: %{item.id => running_entry(item, scope_a)}})
    bot = start_bot(context, paired())
    command(bot, 1, "/progress DEMO-177")
    assert_receive {:api, "sendMessage", %{"text" => report}}
    assert report =~ "Latest activity\nTurn completed"
    refute report =~ "Run started"
  end

  test "progress distinguishes idle workers, a saved issue, and an unknown issue", context do
    start_board(board_item())
    bot = start_bot(context, paired())

    push(bot, [%{"update_id" => 1, "message" => message("/progress", 7, 7)}])
    assert_receive {:api, "sendMessage", %{"text" => idle}}
    assert idle =~ "No issues are running or waiting to retry"

    push(bot, [%{"update_id" => 2, "message" => message("/progress DEMO-177", 7, 7)}])
    assert_receive {:api, "sendMessage", %{"text" => saved}}
    assert saved =~ "DEMO-177 · Foundation"
    assert saved =~ "Its status in Linear is Backlog"
    assert saved =~ "This issue needs your attention. Send /status"

    push(bot, [%{"update_id" => 3, "message" => message("/progress DEMO-999", 7, 7)}])
    assert_receive {:api, "sendMessage", %{"text" => missing}}
    assert missing =~ "I could not find DEMO-999 in this Linear project"
  end

  test "only the paired user can use a current single-use checkpoint button", context do
    item = board_item()
    start_board(item)
    bot = start_bot(context, paired())
    cast_board(bot, [item])
    assert_receive {:api, "sendMessage", params}
    data = get_in(params, ["reply_markup", "inline_keyboard"]) |> hd() |> hd() |> Map.fetch!("callback_data")
    message_id = :sys.get_state(bot).pending |> Map.values() |> hd() |> Map.fetch!(:message_id)
    push(bot, [%{"update_id" => 1, "callback_query" => callback(data, message_id, 99, 99)}])
    refute Orchestrator.snapshot().operator.paused
    push(bot, [%{"update_id" => 2, "callback_query" => callback(data, message_id, 7, 7)}])
    assert Orchestrator.snapshot().operator.paused
    assert_receive {:api, "answerCallbackQuery", %{"text" => "Checking this checkpoint…"}}
    assert_receive {:api, "sendMessage", %{"text" => "Intake paused. Current runs continue."}}
    push(bot, [%{"update_id" => 3, "callback_query" => callback(data, message_id, 7, 7)}])
    assert_receive {:api, "answerCallbackQuery", %{"text" => expired}}
    assert expired =~ "Expired"
    assert :sys.get_state(bot).pending == %{}
    cast_board(bot, [item])
    OperatorTelegram.snapshot(bot)
    refute_receive {:api, "sendMessage", _}, 20
  end

  test "expired and changed approvals are rejected without an action", context do
    item = board_item()
    start_board(item)
    bot = start_bot(context, paired())
    cast_board(bot, [item])
    assert_receive {:api, "sendMessage", params}
    data = get_in(params, ["reply_markup", "inline_keyboard"]) |> hd() |> hd() |> Map.fetch!("callback_data")
    [_, nonce] = String.split(data, ":")
    request = :sys.get_state(bot).pending[nonce]
    :sys.replace_state(bot, &%{&1 | pending: %{nonce => %{request | expires: 0}}})
    push(bot, [%{"update_id" => 1, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert_receive {:api, "answerCallbackQuery", %{"text" => expired}}
    assert expired =~ "Expired"
    :sys.replace_state(bot, &%{&1 | pending: %{nonce => %{request | revision: "old"}}})
    push(bot, [%{"update_id" => 2, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert_receive {:api, "answerCallbackQuery", %{"text" => stale}}
    assert stale =~ "changed"
    refute Orchestrator.snapshot().operator.paused
  end

  test "resume requires a second confirmation and carries the exact issue", context do
    item = board_item()
    start_board(item)
    parent = self()

    bot =
      start_bot(context, paired(),
        resume: fn actual, note ->
          send(parent, {:resume, actual.id, note})
          :ok
        end
      )

    cast_board(bot, [item])
    assert_receive {:api, "sendMessage", params}
    data = get_in(params, ["reply_markup", "inline_keyboard"]) |> Enum.at(1) |> hd() |> Map.fetch!("callback_data")
    request = :sys.get_state(bot).pending |> Map.values() |> hd()
    forged = String.replace_prefix(data, "resume:", "confirm:")
    push(bot, [%{"update_id" => 1, "callback_query" => callback(forged, request.message_id, 7, 7)}])
    assert_receive {:api, "answerCallbackQuery", %{"text" => "Expired or changed checkpoint. Send /status for fresh buttons."}}
    refute_receive {:resume, _, _}, 20

    push(bot, [%{"update_id" => 2, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert_receive {:api, "sendMessage", %{"reply_markup" => markup}}
    refute_receive {:resume, _, _}, 20
    confirm = markup["inline_keyboard"] |> hd() |> hd() |> Map.fetch!("callback_data")
    [_, nonce] = String.split(confirm, ":")
    confirm_request = :sys.get_state(bot).pending[nonce]
    push(bot, [%{"update_id" => 3, "callback_query" => callback(confirm, confirm_request.message_id, 7, 7)}])
    assert_receive {:resume, "one", note}
    assert note =~ "does not grant new tool permissions"
  end

  test "paired /intake requires a distinct confirmation before the queue resumes", context do
    start_board(board_item())
    assert {:ok, _} = Orchestrator.operator_control(Orchestrator, :pause)
    bot = start_bot(context, paired())

    push(bot, [%{"update_id" => 1, "message" => message("/intake", 99, 99)}])
    refute_received {:api, "sendMessage", _}
    push(bot, [%{"update_id" => 2, "message" => message("/intake", 7, 7)}])
    assert_receive {:api, "sendMessage", %{"text" => text}}
    assert text =~ "New work is paused. Issues already running can finish."
    {nonce, review} = bot |> :sys.get_state() |> Map.fetch!(:pending) |> Enum.at(0)

    forged = callback("intake_confirm:" <> nonce, review.message_id, 7, 7)
    push(bot, [%{"update_id" => 3, "callback_query" => forged}])
    assert Orchestrator.snapshot().operator.paused
    review_callback = callback("intake_review:" <> nonce, review.message_id, 7, 7)
    push(bot, [%{"update_id" => 4, "callback_query" => review_callback}])
    assert Orchestrator.snapshot().operator.paused
    {confirm_nonce, confirm} = bot |> :sys.get_state() |> Map.fetch!(:pending) |> Enum.at(0)

    approval = callback("intake_confirm:" <> confirm_nonce, confirm.message_id, 7, 7)
    push(bot, [%{"update_id" => 5, "callback_query" => approval}])
    refute Orchestrator.snapshot().operator.paused

    push(bot, [%{"update_id" => 6, "message" => message("/intake", 7, 7)}])
    {pause_nonce, pause} = bot |> :sys.get_state() |> Map.fetch!(:pending) |> Enum.at(0)
    push(bot, [%{"update_id" => 7, "callback_query" => callback("pause:" <> pause_nonce, pause.message_id, 7, 7)}])
    assert Orchestrator.snapshot().operator.paused
  end

  test "two complete owner options need one tap and reject replay or another option", context do
    item = decision_item(2)
    start_board(item)
    parent = self()

    bot =
      start_bot(context, paired(),
        keyboard_error: true,
        decide: fn actual, option ->
          send(parent, {:decide, actual, option})
          {:ok, :queued}
        end
      )

    {params, request} = publish_decision(bot, item)
    assert params["text"] =~ item.decision.question
    assert params["text"] =~ "Recommended: Option 1."

    for option <- item.decision.options do
      assert params["text"] =~ "Option #{option.id}: #{option.label}\n#{option.description}"
    end

    buttons = choice_buttons(params)
    assert Enum.map(buttons, & &1["text"]) == ["Option 1", "Option 2"]
    assert Enum.all?(buttons, &(byte_size(&1["callback_data"]) <= 64))
    refute inspect(params["reply_markup"]) =~ "Review return"
    data = hd(buttons)["callback_data"]
    push(bot, [%{"update_id" => 1, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert_receive {:api, "answerCallbackQuery", %{"text" => "Checking this checkpoint…"}}
    assert_receive {:api, "editMessageReplyMarkup", %{"message_id" => message_id, "reply_markup" => %{"inline_keyboard" => []}}}
    assert message_id == request.message_id
    assert_receive {:decide, ^item, "1"}, 2_000
    assert_receive {:api, "sendMessage", %{"text" => outcome}}, 2_000
    assert outcome =~ "Selected Option 1: Local accounts"
    assert outcome =~ "returned to Todo"

    for {data, id} <- [{data, 2}, {Enum.at(buttons, 1)["callback_data"], 3}] do
      push(bot, [%{"update_id" => id, "callback_query" => callback(data, request.message_id, 7, 7)}])
      assert_receive {:api, "answerCallbackQuery", %{"text" => rejected}}
      assert rejected =~ "Expired"
    end

    refute_receive {:decide, _, _}, 20
    assert :sys.get_state(bot).answered[item.id] == item.decision.digest
    assert :sys.get_state(bot).pending == %{}
  end

  test "three options remain responsive while an answer is recorded without queueing", context do
    item = decision_item(3)
    start_board(item)
    parent = self()

    bot =
      start_bot(context, paired(),
        decide: fn actual, option ->
          send(parent, {:decision_started, self(), actual.id, option})

          receive do
            :finish -> {:ok, :recorded, :dependency_unresolved}
          end
        end
      )

    {params, request} = publish_decision(bot, item)
    assert Enum.map(choice_buttons(params), & &1["text"]) == ["Option 1", "Option 2", "Option 3"]
    third = Enum.at(item.decision.options, 2)
    assert params["text"] =~ third.description
    data = Enum.at(choice_buttons(params), 2)["callback_data"]
    push(bot, [%{"update_id" => 1, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert_receive {:api, "answerCallbackQuery", _}
    assert_receive {:decision_started, task, "one", "3"}, 2_000
    assert OperatorTelegram.snapshot(bot).status == "connected"
    push(bot, [%{"update_id" => 2, "message" => message("/status", 7, 7)}])
    assert_receive {:api, "sendMessage", %{"text" => "Your answer is still being recorded. I will send the result here."}}
    refute_receive {:api, "sendMessage", %{"reply_markup" => _}}, 20
    send(task, :finish)
    assert_receive {:api, "sendMessage", %{"text" => outcome}}, 2_000
    assert outcome =~ "Selected Option 3: Ask for another approach"
    assert outcome =~ "answer was recorded"
    assert outcome =~ "did not queue the issue"
  end

  test "owner options reject outsiders, forged options, expiry and changed full workpads", context do
    item = decision_item(2)
    start_board(item)
    parent = self()
    bot = start_bot(context, paired(), decide: fn _, _ -> send(parent, :unexpected_decision) end)
    {params, request} = publish_decision(bot, item)
    data = hd(choice_buttons(params))["callback_data"]
    [_, nonce] = String.split(data, ":")

    push(bot, [%{"update_id" => 1, "callback_query" => callback(data, request.message_id, 99, 99)}])
    refute_receive {:api, "answerCallbackQuery", _}, 20
    forged = "option_3:" <> nonce
    push(bot, [%{"update_id" => 2, "callback_query" => callback(forged, request.message_id, 7, 7)}])
    assert_receive {:api, "answerCallbackQuery", %{"text" => rejected}}
    assert rejected =~ "Expired"

    :sys.replace_state(bot, &%{&1 | pending: %{nonce => %{request | expires: 0}}})
    push(bot, [%{"update_id" => 3, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert_receive {:api, "answerCallbackQuery", %{"text" => rejected}}
    assert rejected =~ "Expired"

    :sys.replace_state(bot, &%{&1 | pending: %{nonce => request}})
    changed = %{item | workpad: item.workpad <> "\nChanged without a timestamp update."}
    :sys.replace_state(OperatorBoard, &%{&1 | issues: [changed]})
    push(bot, [%{"update_id" => 4, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert_receive {:api, "sendMessage", %{"text" => refused}}, 2_000
    assert refused =~ "could not be confirmed"
    refute_receive :unexpected_decision, 20

    push(bot, [%{"update_id" => 5, "message" => message("/status", 7, 7)}])
    assert_receive {:api, "sendMessage", fresh}
    request = :sys.get_state(bot).pending |> Map.values() |> hd()
    changed_digest = %{changed | decision: %{changed.decision | digest: "different-definition"}}
    :sys.replace_state(OperatorBoard, &%{&1 | issues: [changed_digest]})
    data = hd(choice_buttons(fresh))["callback_data"]
    push(bot, [%{"update_id" => 6, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert_receive {:api, "sendMessage", %{"text" => refused}}, 2_000
    assert refused =~ "could not be confirmed"
    refute_receive :unexpected_decision, 20
  end

  test "new questions alert once and fresh status replaces older buttons for the same issue", context do
    item = decision_item(2)
    start_board(item)
    bot = start_bot(context, paired())
    {params, old} = publish_decision(bot, item)
    old_data = hd(choice_buttons(params))["callback_data"]
    cast_board(bot, [item])
    OperatorTelegram.snapshot(bot)
    refute_receive {:api, "sendMessage", _}, 20

    changed = %{item | decision: %{item.decision | digest: "question-two", question: "Choose a different account boundary?"}, workpad: "new question"}
    :sys.replace_state(OperatorBoard, &%{&1 | issues: [changed]})
    {fresh, replacement} = publish_decision(bot, changed)
    assert fresh["text"] =~ changed.decision.question
    assert_receive {:api, "editMessageReplyMarkup", %{"message_id" => old_id}}
    assert old_id == old.message_id
    assert map_size(:sys.get_state(bot).pending) == 1

    push(bot, [%{"update_id" => 1, "callback_query" => callback(old_data, old.message_id, 7, 7)}])
    assert_receive {:api, "answerCallbackQuery", %{"text" => rejected}}
    assert rejected =~ "Expired"
    push(bot, [%{"update_id" => 2, "message" => message("/status", 7, 7)}])
    assert_receive {:api, "sendMessage", %{"reply_markup" => _}}
    assert_receive {:api, "editMessageReplyMarkup", %{"message_id" => replacement_id}}
    assert replacement_id == replacement.message_id
    assert map_size(:sys.get_state(bot).pending) == 1
    refute Enum.any?(:sys.get_state(bot).pending, fn {_nonce, record} -> record.message_id == replacement.message_id end)
  end

  test "oversized or invalid owner questions never get truncated consent or generic resume buttons", context do
    item = decision_item(2)
    oversized = put_in(item.decision.options, Enum.map(item.decision.options, &%{&1 | description: String.duplicate("💬", 2_000)}))
    start_board(oversized)
    bot = start_bot(context, paired())
    cast_board(bot, [oversized])
    assert_receive {:api, "sendMessage", params}
    assert params["text"] =~ "too long"
    assert params["text"] =~ "Open the local dashboard"
    refute inspect(params["reply_markup"]) =~ "callback_data"
    assert :sys.get_state(bot).pending == %{}

    invalid = %{item | decision: nil, decision_error: :invalid_question, workpad: "invalid question"}
    cast_board(bot, [invalid])
    assert_receive {:api, "sendMessage", params}
    assert params["text"] =~ "valid set of options"
    refute inspect(params["reply_markup"]) =~ "callback_data"

    host = %{invalid | host_receipt_required: true, workpad: "owner question and browser prerequisite"}
    cast_board(bot, [host])
    assert_receive {:api, "sendMessage", params}
    markup = inspect(params["reply_markup"])
    assert markup =~ "Run browser tests on Mac"
    refute markup =~ "resume:"
    refute markup =~ "option_"
  end

  test "an active owner question waits for Backlog without offering generic resume", context do
    item = %{decision_item(2) | state: "In Progress", state_type: "started", attention: false}
    start_board(item)
    bot = start_bot(context, paired())
    cast_board(bot, [item])
    assert_receive {:api, "sendMessage", params}
    assert params["text"] =~ "after the worker saves this decision in Backlog"
    refute inspect(params["reply_markup"]) =~ "callback_data"

    parked = %{item | state: "Backlog", state_type: "backlog", attention: true, revision: "parked-revision"}
    :sys.replace_state(OperatorBoard, &%{&1 | issues: [parked]})
    {params, _request} = publish_decision(bot, parked)
    assert Enum.map(choice_buttons(params), & &1["text"]) == ["Option 1", "Option 2"]
  end

  test "recorded answers do not claim a queue update succeeded or failed without confirmation", context do
    item = decision_item(2)
    start_board(item)
    bot = start_bot(context, paired(), decide: fn _, _ -> {:ok, :recorded, :queue_update_unconfirmed} end)
    {params, request} = publish_decision(bot, item)
    data = hd(choice_buttons(params))["callback_data"]
    push(bot, [%{"update_id" => 1, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert_receive {:api, "sendMessage", %{"text" => outcome}}, 2_000
    assert outcome =~ "answer was recorded"
    assert outcome =~ "could not confirm whether the issue moved to Todo"
    refute outcome =~ "returned to Todo"
    refute outcome =~ "not moved to Todo"
  end

  test "an existing answer needs explicit status renewal and cannot be replaced", context do
    item = decision_item(2)
    start_board(item)
    bot = start_bot(context, paired(), decide: fn _, _ -> {:error, :decision_already_answered} end)
    {params, request} = publish_decision(bot, item)
    data = hd(choice_buttons(params))["callback_data"]
    push(bot, [%{"update_id" => 1, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert_receive {:api, "sendMessage", %{"text" => outcome}}, 2_000
    assert outcome =~ "already has a recorded answer"
    assert outcome =~ "No replacement was saved"
    push(bot, [%{"update_id" => 2, "message" => message("/status", 7, 7)}])
    assert_receive {:api, "sendMessage", params}
    assert params["text"] =~ "An answer is already recorded"
    assert params["text"] =~ "A different option cannot replace it"
    assert Enum.map(choice_buttons(params), & &1["text"]) == ["Option 1", "Option 2"]
  end

  test "status can reconcile the same saved answer after an unconfirmed workpad update", context do
    item = decision_item(2)
    start_board(item)
    calls = start_supervised!({Agent, fn -> 0 end})

    bot =
      start_bot(context, paired(),
        decide: fn _, "1" ->
          case Agent.get_and_update(calls, &{&1, &1 + 1}) do
            0 -> {:ok, :recorded, :workpad_update_unconfirmed}
            _ -> {:ok, :queued}
          end
        end
      )

    {params, first} = publish_decision(bot, item)
    data = hd(choice_buttons(params))["callback_data"]
    push(bot, [%{"update_id" => 1, "callback_query" => callback(data, first.message_id, 7, 7)}])
    assert_receive {:api, "sendMessage", %{"text" => recorded}}, 2_000
    assert recorded =~ "answer was recorded"
    cast_board(bot, [item])
    OperatorTelegram.snapshot(bot)
    refute_receive {:api, "sendMessage", _}, 20

    push(bot, [%{"update_id" => 2, "message" => message("/status", 7, 7)}])
    assert_receive {:api, "sendMessage", fresh}
    assert fresh["text"] =~ "Choose that same option to retry applying it"
    request = :sys.get_state(bot).pending |> Map.values() |> hd()
    data = hd(choice_buttons(fresh))["callback_data"]
    push(bot, [%{"update_id" => 3, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert_receive {:api, "sendMessage", %{"text" => queued}}, 2_000
    assert queued =~ "returned to Todo"
    assert Agent.get(calls, & &1) == 2
  end

  test "test question accepts one private reply without invoking production controls", context do
    before = Orchestrator.snapshot().operator
    parent = self()

    bot =
      start_bot(context, paired(),
        decide: fn _, _ -> send(parent, :unexpected_decide) end,
        resume: fn _, _ -> send(parent, :unexpected_resume) end
      )

    SymphonyElixirWeb.ObservabilityPubSub.subscribe()
    assert :ok = OperatorTelegram.test_question(bot)
    assert_receive {:api, "sendMessage", params}
    assert params["text"] =~ "TEST ONLY"
    assert params["text"] =~ "Option 1: Accept test"
    assert params["text"] =~ "Option 2: Decline test"
    assert params["text"] =~ "No Linear issue, intake setting, or project work will change"
    assert Enum.map(choice_buttons(params), & &1["text"]) == ["Option 1", "Option 2"]
    assert OperatorTelegram.snapshot(bot).last_test.status == "pending"
    assert_receive :observability_updated
    request = :sys.get_state(bot).pending |> Map.values() |> hd()
    data = hd(choice_buttons(params))["callback_data"]

    push(bot, [%{"update_id" => 1, "callback_query" => callback(data, request.message_id, 99, 99)}])
    assert OperatorTelegram.snapshot(bot).last_test.status == "pending"
    push(bot, [%{"update_id" => 2, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert OperatorTelegram.snapshot(bot).last_test.status == "accepted"
    assert_receive :observability_updated
    assert_receive {:api, "sendMessage", %{"text" => "Test accepted. Linear issues, intake, and project work were not changed."}}
    assert Orchestrator.snapshot().operator == before
    refute_receive :unexpected_decide, 20
    refute_receive :unexpected_resume, 20
  end

  test "test command supports decline and rejects forged controls, wrong messages and replay", context do
    before = Orchestrator.snapshot().operator
    bot = start_bot(context, paired())
    push(bot, [%{"update_id" => 1, "message" => message("/test", 99, 99)}])
    refute_receive {:api, "sendMessage", _}, 20
    push(bot, [%{"update_id" => 2, "message" => message("/test", 7, 7)}])
    assert_receive {:api, "sendMessage", params}
    request = :sys.get_state(bot).pending |> Map.values() |> hd()
    data = Enum.at(choice_buttons(params), 1)["callback_data"]
    [_, nonce] = String.split(data, ":")

    push(bot, [%{"update_id" => 3, "callback_query" => callback("pause:" <> nonce, request.message_id, 7, 7)}])
    assert OperatorTelegram.snapshot(bot).last_test.status == "pending"
    push(bot, [%{"update_id" => 4, "callback_query" => callback(data, request.message_id + 1, 7, 7)}])
    assert OperatorTelegram.snapshot(bot).last_test.status == "pending"
    push(bot, [%{"update_id" => 5, "callback_query" => callback(data, request.message_id, 7, 7)}])
    assert OperatorTelegram.snapshot(bot).last_test.status == "declined"
    push(bot, [%{"update_id" => 6, "callback_query" => callback(hd(choice_buttons(params))["callback_data"], request.message_id, 7, 7)}])
    assert OperatorTelegram.snapshot(bot).last_test.status == "declined"
    assert Orchestrator.snapshot().operator == before
  end

  test "unconfirmed answers can be reconciled with status and restart rejects old buttons", context do
    item = decision_item(2)
    start_board(item)
    bot = start_bot(context, paired(), decide: fn _, _ -> {:error, :receipt_unconfirmed} end)
    {params, old} = publish_decision(bot, item)
    data = hd(choice_buttons(params))["callback_data"]
    push(bot, [%{"update_id" => 1, "callback_query" => callback(data, old.message_id, 7, 7)}])
    assert_receive {:api, "answerCallbackQuery", %{"text" => "Checking this checkpoint…"}}
    assert_receive {:api, "sendMessage", %{"text" => refusal}}, 2_000
    assert refusal =~ "could not be confirmed"
    assert :sys.get_state(bot).answered == %{}
    push(bot, [%{"update_id" => 2, "message" => message("/status", 7, 7)}])
    assert_receive {:api, "sendMessage", fresh}
    request = :sys.get_state(bot).pending |> Map.values() |> hd()
    fresh_data = hd(choice_buttons(fresh))["callback_data"]

    stop_supervised!(OperatorTelegram)
    restarted = start_bot(context, :existing)
    push(restarted, [%{"update_id" => 3, "callback_query" => callback(fresh_data, request.message_id, 7, 7)}])
    assert_receive {:api, "answerCallbackQuery", %{"text" => expired}}
    assert expired =~ "Expired"
    push(restarted, [%{"update_id" => 4, "message" => message("/status", 7, 7)}])
    assert_receive {:api, "sendMessage", recovered}
    assert Enum.map(choice_buttons(recovered), & &1["text"]) == ["Option 1", "Option 2"]
  end

  test "failed polling is visible and existing insecure credentials are never overwritten", context do
    path = Path.join(context.root, "telegram.json")
    File.write!(path, Jason.encode!(paired()))
    File.chmod!(path, 0o644)
    bot = start_bot(context, :existing)
    assert OperatorTelegram.snapshot(bot).status == "not connected"
    assert {:error, :telegram_setup_failed} = OperatorTelegram.setup(bot, @token)
    assert OperatorTelegram.snapshot(__MODULE__.Missing).status == "unavailable"
    assert OperatorTelegram.start_link() == :ignore
    assert :ok = OperatorTelegram.notify([])
    assert :ok = OperatorTelegram.verification_finished("DEMO-177", {:error, :offline})
  end

  test "unavailable bot and unwritable pairing state leave the chat unpaired", context do
    assert {:error, :telegram_unavailable} = OperatorTelegram.setup(__MODULE__.Missing, @token)
    assert {:error, :telegram_unavailable} = OperatorTelegram.test_question(__MODULE__.Missing)
    credentials = %{"token" => @token, "username" => "fixture_bot", "pair_code" => "valid", "pair_expires" => System.system_time(:second) + 300}
    bot = start_bot(context, credentials)
    path = Path.join(context.root, "telegram.json")
    File.rm!(path)
    File.mkdir!(path)
    assert {:error, :credential_write_failed} = OperatorTelegram.renew_pairing(bot)
    push(bot, [%{"update_id" => 1, "message" => message("/start valid", 7, 7)}])
    assert OperatorTelegram.snapshot(bot).status == "waiting for private pairing"
    GenServer.cast(bot, {:verification, OperatorScope.observation_id(), "ENG-1", {:ok, %{"status" => "passed"}}})
    assert OperatorTelegram.snapshot(bot).pairing_url =~ "start=valid"
    refute_received {:api, "sendMessage", _}
  end

  test "duplicate polls, reordered updates and unrelated commands never duplicate actions", context do
    bot = start_bot(context, paired())
    poll = next_poll()
    send(Process.whereis(bot), :poll)
    assert :sys.get_state(bot).poll.pid == poll
    refute_receive {:telegram_poll, _}, 20

    send(
      poll,
      {:updates,
       [
         %{"update_id" => 8, "message" => message("/unknown", 7, 7)},
         %{"update_id" => 7, "message" => message("/test", 7, 7)},
         "malformed",
         %{"update_id" => 9, "message" => false}
       ]}
    )

    eventually(fn -> :sys.get_state(bot).offset == 10 end)
    assert OperatorTelegram.snapshot(bot).last_test == nil
    refute_received {:api, "sendMessage", _}

    command(bot, 10, "/progress ENG-other")
    assert_receive {:api, "sendMessage", %{"text" => text}}
    assert text =~ "add an issue number"
  end

  test "poll failures appear in the dashboard and a successful poll clears the error", context do
    bot = start_bot(context, paired())
    first = next_poll()
    send(first, {:poll_error, :timeout})
    eventually(fn -> (OperatorTelegram.snapshot(bot).error || "") =~ "unreachable" end)
    send(Process.whereis(bot), :poll)
    second = next_poll()
    Process.exit(second, :kill)
    eventually(fn -> (OperatorTelegram.snapshot(bot).error || "") =~ "polling failed" end)
    send(Process.whereis(bot), :poll)
    push(bot, [%{"update_id" => 1}])
    assert OperatorTelegram.snapshot(bot).error == nil
  end

  test "shutdown cancels outstanding polling and decision tasks, and system status redacts the token", context do
    item = decision_item(2)
    start_board(item)
    parent = self()

    wait_for_shutdown = fn _, _ ->
      send(parent, {:decision_task, self()})

      receive do
        :never -> :ok
      end
    end

    bot = start_bot(context, paired(), decide: wait_for_shutdown)
    {params, request} = publish_decision(bot, item)
    tap(bot, 1, hd(choice_buttons(params))["callback_data"], request)
    assert_receive {:decision_task, worker}
    poll = next_poll()
    assert inspect(:sys.get_status(bot)) =~ "redacted"
    refute inspect(:sys.get_status(bot)) =~ @token
    refs = Enum.map([worker, poll], &Process.monitor/1)
    GenServer.stop(bot)
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _})
  end

  test "an interrupted decision does not mark the question answered", context do
    item = decision_item(2)
    start_board(item)
    bot = start_bot(context, paired(), decide: fn _, _ -> exit(:normal) end)
    {params, request} = publish_decision(bot, item)
    tap(bot, 1, hd(choice_buttons(params))["callback_data"], request)
    assert_receive {:api, "sendMessage", %{"text" => failure}}
    assert failure =~ "The answer could not be confirmed"
    assert :sys.get_state(bot).answered == %{}
  end

  test "verification notifications replace only the matching issue and explain every outcome", context do
    item = %{board_item() | host_receipt_required: true}
    other = %{item | identifier: "ENG-8", id: "sibling", attention: false}
    bot = start_bot(context, paired())
    cast_board(bot, [item, other])
    assert_receive {:api, "sendMessage", %{"text" => first}}
    assert first =~ "Run browser tests on Mac"

    for {status, expected} <- [{"passed", "passed on this Mac"}, {"stale", "source changed"}, {"failed", "tests failed"}] do
      receipt = %{"status" => status}
      GenServer.cast(bot, {:verification, OperatorScope.observation_id(), item.identifier, {:ok, receipt}})
      assert_receive {:api, "sendMessage", %{"text" => result}}
      assert result =~ expected
      assert_receive {:api, "sendMessage", %{"text" => attention}}
      if status == "passed", do: assert(attention =~ "passed on this Mac for the saved source")
      assert [%{verification: ^receipt}, ^other] = :sys.get_state(bot).items
    end

    GenServer.cast(bot, {:verification, OperatorScope.observation_id(), item.identifier, {:error, :workspace_missing}})
    assert_receive {:api, "sendMessage", %{"text" => result}}
    assert result =~ "could not finish"
    assert [%{verification: %{"status" => "failed"}}, ^other] = :sys.get_state(bot).items
  end

  test "the Telegram HTTP interface accepts only a successful Telegram result" do
    previous = Req.default_options()
    on_exit(fn -> Req.default_options(previous) end)

    Req.default_options(
      Keyword.put(previous, :plug, fn conn ->
        assert conn.host == "api.telegram.org"
        assert conn.method == "POST"
        assert conn.request_path == "/bot#{@token}/getMe"
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        reply =
          case Jason.decode!(body) do
            %{"case" => "ok"} -> {200, %{"ok" => true, "result" => %{"username" => "local_fixture"}}}
            %{"case" => "denied"} -> {200, %{"ok" => false}}
            %{"case" => "rejected"} -> {403, %{"ok" => false}}
            %{"case" => "offline"} -> {503, %{}}
          end

        {status, response} = reply
        conn |> Plug.Conn.put_resp_content_type("application/json") |> Plug.Conn.send_resp(status, Jason.encode!(response))
      end)
    )

    assert {:ok, %{"username" => "local_fixture"}} = OperatorTelegram.request(@token, "getMe", %{"case" => "ok"})

    assert {:error, :telegram_rejected} = OperatorTelegram.request(@token, "getMe", %{"case" => "rejected"})

    for status <- ["denied", "offline"] do
      assert {:error, :telegram_request_failed} = OperatorTelegram.request(@token, "getMe", %{"case" => status})
    end
  end

  test "progress reports an unavailable scheduler and a disconnected board", context do
    bot = start_bot(context, paired())
    :sys.suspend(Orchestrator)

    try do
      send(next_poll(), {:updates, [%{"update_id" => 1, "message" => message("/progress", 7, 7)}]})
      assert_receive {:api, "sendMessage", %{"text" => unavailable}}, 4_000
      assert unavailable =~ "live work status is unavailable"
    after
      :sys.resume(Orchestrator)
    end

    command(bot, 2, "/progress ENG-9")
    assert_receive {:api, "sendMessage", %{"text" => missing}}
    assert missing =~ "could not read the saved progress for ENG-9"
    command(bot, 3, "/status")
    assert_receive {:api, "sendMessage", %{"text" => stale}}
    assert stale =~ "could not read the saved questions"
  end

  test "progress limits the summary and distinguishes running, retrying and blocked work", context do
    item = board_item()

    running = fn identifier, last_report ->
      %{
        scope_id: :memory,
        identifier: identifier,
        issue: %Issue{identifier: identifier, state: "In Progress"},
        started_at: DateTime.add(DateTime.utc_now(), -3_900),
        last_codex_timestamp: last_report,
        last_codex_message: nil,
        last_codex_event: nil,
        session_id: nil,
        codex_app_server_pid: nil,
        codex_input_tokens: 0,
        codex_output_tokens: 0,
        codex_total_tokens: 0
      }
    end

    retry = %{scope_id: :memory, identifier: "ENG-3", attempt: 2, due_at_ms: System.monotonic_time(:millisecond)}

    :sys.replace_state(Orchestrator, fn state ->
      %{
        state
        | running: %{"a" => running.("ENG-1", nil), "b" => running.("ENG-2", DateTime.utc_now())},
          retry_attempts: %{"c" => retry},
          blocked: %{"d" => %{scope_id: :memory, identifier: "ENG-4"}}
      }
    end)

    start_board(%{item | attention: false})
    bot = start_bot(context, paired())
    command(bot, 1, "/progress")
    assert_receive {:api, "sendMessage", %{"text" => report}}
    assert report =~ "more issues have worker activity"
    assert report =~ "1h 5m"
    assert report =~ "first recorded worker update"
    assert report =~ "last reported activity"
    assert report =~ "Attempt 2"
    assert report =~ "saved issue details are unavailable"
    command(bot, 2, "/progress ENG-4")
    assert_receive {:api, "sendMessage", %{"text" => blocked}}
    assert blocked =~ "This run stopped and needs attention"
  end

  test "a summary with lengthy Unicode issue details offers the single-issue command", context do
    item = board_item()
    text = String.duplicate("📦", 160)
    details = %{item | title: text, stage: text, milestone: %{name: text}, next_action: text, attention: false}
    issues = for n <- 1..3, do: %{details | id: "issue-#{n}", identifier: "ENG-#{n}"}

    retries =
      Map.new(issues, fn issue ->
        {issue.id, %{scope_id: :memory, identifier: issue.identifier, attempt: 1, due_at_ms: System.monotonic_time(:millisecond)}}
      end)

    :sys.replace_state(Orchestrator, &%{&1 | retry_attempts: retries})
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, issues} end})
    eventually(fn -> length(OperatorBoard.snapshot().issues) == 3 end)
    bot = start_bot(context, paired())
    command(bot, 1, "/progress")
    assert_receive {:api, "sendMessage", %{"text" => summary}}
    assert summary =~ "too long for one message"
    command(bot, 2, "/progress ENG-1")
    assert_receive {:api, "sendMessage", %{"text" => detail}}
    assert detail =~ "ENG-1"
    assert detail =~ text
  end

  test "status distinguishes a healthy board with no alerts from unavailable intake controls", context do
    start_board(%{board_item() | attention: false})
    bot = start_bot(context, paired())
    command(bot, 1, "/status")
    assert_receive {:api, "sendMessage", %{"text" => status}}
    assert status =~ "No saved questions or problems"
    :sys.replace_state(Orchestrator, &%{&1 | operator_state_error: :invalid_operator_state})
    command(bot, 2, "/intake")
    assert_receive {:api, "sendMessage", %{"text" => intake}}
    assert intake =~ "could not check"
    assert :sys.get_state(bot).pending == %{}
  end

  test "failed Telegram deliveries leave the test, intake and issue actions available to retry", context do
    item = board_item()
    bot = start_bot(context, paired(), send_result: fn _ -> {:error, :unreachable} end)
    assert {:error, :test_question_failed} = OperatorTelegram.test_question(bot)
    assert OperatorTelegram.snapshot(bot).last_test == nil
    command(bot, 1, "/intake")
    cast_board(bot, [item])
    assert :sys.get_state(bot).seen == %{}
    assert :sys.get_state(bot).pending == %{}
    assert_receive {:api, "sendMessage", %{"reply_markup" => _}}
  end

  test "invalid option rows get no consent buttons and a recommendation is optional", context do
    valid = decision_item(2)
    bot = start_bot(context, paired())

    for options <- [[nil, hd(valid.decision.options)], "unavailable"] do
      item = put_in(valid.decision.options, options)
      cast_board(bot, [item])
      assert_receive {:api, "sendMessage", %{"text" => explanation, "reply_markup" => buttons}}
      assert explanation =~ "does not yet have a valid set"
      refute inspect(buttons) =~ "option_"
    end

    item = put_in(valid.decision.recommended, nil)
    {params, _request} = publish_decision(bot, item)
    refute params["text"] =~ "Recommended"
    assert length(choice_buttons(params)) == 2
  end

  for {reason, explanation} <- [
        {:issue_held, "held or already running"},
        {:host_verification_required, "browser tests on this Mac"},
        {:operator_state_unavailable, "factory controls need attention"},
        {:todo_state_unavailable, "Another queue or health condition"}
      ] do
    @reason reason
    @explanation explanation
    test "an answer recorded with #{reason} includes the remaining condition", context do
      item = decision_item(2)
      start_board(item)
      bot = start_bot(context, paired(), decide: fn _, _ -> {:ok, :recorded, @reason} end)
      {params, request} = publish_decision(bot, item)
      tap(bot, 1, hd(choice_buttons(params))["callback_data"], request)
      assert_receive {:api, "sendMessage", %{"text" => reply}}
      assert reply =~ "answer was recorded"
      assert reply =~ @explanation
    end
  end

  test "Telegram uses the selected project name, credentials file and available verification command", context do
    store = SymphonyElixir.WorkflowStore
    original = :sys.get_state(store)
    on_exit(fn -> :sys.replace_state(store, fn _ -> original end) end)
    item = %{board_item() | host_receipt_required: true}
    :sys.replace_state(store, &%{&1 | settings: %{&1.settings | project: %{"name" => "Catalogue", "verification" => []}}})
    path = Path.join([context.root, ".symphony", "telegram.json"])
    :ok = OperatorState.save(path, paired())
    bot = start_bot(context, :profile_default)
    assert :sys.get_state(bot).path == path
    assert OperatorTelegram.snapshot(bot).status == "connected"
    command(bot, 1, "/progress")
    assert_receive {:api, "sendMessage", %{"text" => progress}}
    assert progress =~ "Catalogue progress"
    cast_board(bot, [item])
    assert_receive {:api, "sendMessage", %{"text" => guidance, "reply_markup" => markup}}
    assert guidance =~ "Add a host verification command"
    refute inspect(markup) =~ "verify:"
  end

  test "a change to intake invalidates an older button and a stale board cannot resume it", context do
    bot = start_bot(context, paired())
    command(bot, 1, "/intake")
    {nonce, pause} = Enum.at(:sys.get_state(bot).pending, 0)
    assert {:ok, _} = Orchestrator.operator_control(Orchestrator, :pause)
    tap(bot, 2, "pause:" <> nonce, pause)
    assert_receive {:api, "answerCallbackQuery", %{"text" => expired}}
    assert expired =~ "Expired or changed"

    command(bot, 3, "/intake")
    {nonce, review} = Enum.at(:sys.get_state(bot).pending, 0)
    tap(bot, 4, "intake_review:" <> nonce, review)
    {nonce, confirm} = Enum.at(:sys.get_state(bot).pending, 0)
    tap(bot, 5, "intake_confirm:" <> nonce, confirm)
    assert_receive {:api, "sendMessage", %{"text" => "Intake could not resume." <> _}}
    assert Orchestrator.snapshot().operator.paused
  end

  test "Telegram distinguishes unconfirmed intake and verification from definite refusal", context do
    item = %{board_item() | host_receipt_required: true}
    start_board(item)
    attempts = :counters.new(1, [])

    operate = fn action, _target ->
      :counters.add(attempts, 1, 1)

      if action == :pause and :counters.get(attempts, 1) == 2,
        do: {:error, :stale_target},
        else: {:error, :operator_call_unconfirmed}
    end

    bot = start_bot(context, paired(), operate: operate)
    command(bot, 1, "/intake")
    tap_pending(bot, 2, "pause")
    assert_receive {:api, "sendMessage", %{"text" => "The intake change is unconfirmed." <> _}}
    command(bot, 3, "/intake")
    tap_pending(bot, 4, "pause")
    assert_receive {:api, "sendMessage", %{"text" => "Pause could not be saved." <> _}}

    assert {:ok, _} = Orchestrator.operator_control(Orchestrator, :pause)
    command(bot, 5, "/intake")
    tap_pending(bot, 6, "intake_review")
    tap_pending(bot, 7, "intake_confirm")
    assert_receive {:api, "sendMessage", %{"text" => "The intake change is unconfirmed." <> _}}

    cast_board(bot, [item])
    assert_receive {:api, "sendMessage", %{"reply_markup" => _}}
    tap_pending(bot, 8, "verify")
    assert_receive {:api, "sendMessage", %{"text" => "The request status is unconfirmed." <> _}}
  end

  test "an unconfirmed Todo mutation keeps the paired checkpoint available for inspection", context do
    item = board_item()
    start_board(item)
    bot = start_bot(context, paired(), resume: fn _, _ -> {:error, :resume_unconfirmed} end)
    publish_decision(bot, item)
    tap_pending(bot, 1, "resume")
    tap_pending(bot, 2, "confirm")
    assert_receive {:api, "sendMessage", %{"text" => "The move to Todo is unconfirmed." <> _}}
    assert OperatorBoard.snapshot().issues == [item]
  end

  test "verification pauses intake and starts only a check the board accepts", context do
    item = %{board_item() | host_receipt_required: true}
    start_board(item)
    bot = start_bot(context, paired())
    {_params, request} = publish_decision(bot, item)
    {nonce, _} = Enum.at(:sys.get_state(bot).pending, 0)
    tap(bot, 1, "verify:" <> nonce, request)
    assert_receive {:api, "sendMessage", %{"text" => "The tests could not start." <> _}}
    assert %{running: [], operator: %{paused: true, error: nil}} = Orchestrator.snapshot()

    # The board can start a check once it has observed a workspace. Its actual
    # verification still fails locally because the fixture has no Git origin.
    item = %{item | workspace: context.root}
    :sys.replace_state(OperatorBoard, &%{&1 | issues: [item], fetch: fn -> {:ok, [item]} end})
    command(bot, 2, "/status")
    {nonce, request} = Enum.at(:sys.get_state(bot).pending, 0)
    tap(bot, 3, "verify:" <> nonce, request)
    assert_receive {:api, "sendMessage", %{"text" => "The Mac started the browser tests for DEMO-177." <> _}}
    eventually(fn -> OperatorBoard.snapshot().verification_error != nil end)
  end

  test "failed return confirmation delivery and a refused resume both preserve the checkpoint", context do
    item = board_item()
    start_board(item)
    parent = self()

    deliver = fn %{"text" => text} ->
      if String.starts_with?(text, "Return DEMO-177 to Todo?") do
        send(parent, {:deliver_confirmation, self()})

        receive do
          :deny -> {:error, :offline}
          :allow -> {:ok, %{"message_id" => 42}}
        end
      else
        {:ok, %{"message_id" => 30}}
      end
    end

    bot = start_bot(context, paired(), send_result: deliver)
    {_params, _} = publish_decision(bot, item)
    {nonce, request} = Enum.at(:sys.get_state(bot).pending, 0)
    send(next_poll(), {:updates, [%{"update_id" => 1, "callback_query" => callback("resume:" <> nonce, request.message_id, 7, 7)}]})
    assert_receive {:deliver_confirmation, sender}
    send(sender, :deny)
    assert_receive {:api, "sendMessage", %{"text" => "Confirmation could not be sent." <> _}}
    assert :sys.get_state(bot).pending == %{}

    command(bot, 2, "/status")
    {nonce, request} = Enum.at(:sys.get_state(bot).pending, 0)
    send(next_poll(), {:updates, [%{"update_id" => 3, "callback_query" => callback("resume:" <> nonce, request.message_id, 7, 7)}]})
    assert_receive {:deliver_confirmation, sender}
    send(sender, :allow)
    assert_receive {:api, "sendMessage", %{"text" => "Waiting for your explicit confirmation."}}
    {nonce, request} = Enum.at(:sys.get_state(bot).pending, 0)
    tap(bot, 4, "confirm:" <> nonce, request)
    assert_receive {:api, "sendMessage", %{"text" => "Resume was refused" <> _}}
    assert OperatorBoard.snapshot().issues == [item]
  end

  test "an outstanding button from an older action version cannot operate intake", context do
    bot = start_bot(context, paired())
    command(bot, 1, "/intake")
    {nonce, request} = Enum.at(:sys.get_state(bot).pending, 0)
    # A rolling code upgrade can leave outstanding buttons from an earlier release.
    :sys.replace_state(bot, &put_in(&1.pending[nonce].actions, ["old_action"]))
    tap(bot, 2, "old_action:" <> nonce, request)
    assert_receive {:api, "sendMessage", %{"text" => "Unsupported action. Use /status."}}
    refute Orchestrator.snapshot().operator.paused
    assert :sys.get_state(bot).pending == %{}
  end

  defp command(bot, id, text), do: push(bot, [%{"update_id" => id, "message" => message(text, 7, 7)}])

  defp tap(bot, id, data, request),
    do: push(bot, [%{"update_id" => id, "callback_query" => callback(data, request.message_id, 7, 7)}])

  defp tap_pending(bot, id, action) do
    {nonce, binding} = Enum.find(:sys.get_state(bot).pending, fn {_nonce, binding} -> action in binding.actions end)
    tap(bot, id, action <> ":" <> nonce, binding)
  end

  defp start_bot(context, credentials, options \\ []) do
    path = Path.join(context.root, "telegram.json")
    if is_map(credentials), do: OperatorState.save(path, credentials)
    parent = self()

    request = fn _token, method, params -> fake_request(parent, method, params, options) end
    name = Keyword.get(options, :name, Module.concat(__MODULE__, :Bot))

    if credentials == :profile_default do
      start = {GenServer, :start_link, [OperatorTelegram, [request: request], [name: name]]}
      start_supervised!(%{id: OperatorTelegram, start: start})
    else
      start_supervised!({OperatorTelegram, Keyword.merge([name: name, credentials_path: path, request: request], options)})
    end

    name
  end

  defp fake_request(parent, "getUpdates", _params, _options) do
    send(parent, {:telegram_poll, self()})

    receive do
      {:updates, updates} -> {:ok, updates}
      {:poll_error, reason} -> {:error, reason}
    end
  end

  defp fake_request(parent, "getMe" = method, params, _options) do
    send(parent, {:api, method, params})
    {:ok, %{"username" => "factory_fixture_bot"}}
  end

  defp fake_request(parent, method, params, options) do
    send(parent, {:api, method, params})

    case options[:send_result] do
      respond when method == "sendMessage" and is_function(respond, 1) -> respond.(params)
      _ -> api_result(method, options)
    end
  end

  defp api_result("editMessageReplyMarkup", options) do
    if Keyword.get(options, :keyboard_error, false), do: {:error, :keyboard_update_failed}, else: {:ok, %{}}
  end

  defp api_result(_method, _options), do: {:ok, %{"message_id" => System.unique_integer([:positive])}}

  defp raw_scope(context, project) do
    write_workflow_file!(Workflow.workflow_file_path(),
      workspace_root: context.root,
      tracker_project_slug: project,
      tracker_endpoint: "http://127.0.0.1:27181/graphql",
      tracker_api_token: "loopback-fixture-token",
      poll_interval_ms: 600_000,
      server_port: 0
    )

    assert {:ok, %{id: id}} = OperatorScope.current()
    id
  end

  defp running_entry(item, scope) do
    %{
      scope_id: scope,
      identifier: item.identifier,
      issue: %Issue{id: item.id, identifier: item.identifier, state: item.state},
      started_at: DateTime.add(DateTime.utc_now(), -300),
      session_id: nil,
      codex_app_server_pid: nil,
      codex_input_tokens: 0,
      codex_output_tokens: 0,
      codex_total_tokens: 0,
      last_codex_timestamp: DateTime.utc_now(),
      last_codex_event: :notification,
      last_codex_message: "private worker payload fixture"
    }
  end

  defp start_board(item) do
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end})
    eventually(fn -> OperatorBoard.snapshot().issues != [] end)
  end

  defp push(bot, updates) do
    task = next_poll()
    send(task, {:updates, updates})
    last = List.last(updates)["update_id"]
    eventually(fn -> :sys.get_state(bot).offset == last + 1 end)
  end

  defp next_poll do
    assert_receive {:telegram_poll, task}, 2_000
    if Process.alive?(task), do: task, else: next_poll()
  end

  defp cast_board(bot, items), do: GenServer.cast(bot, {:scoped_board, OperatorScope.observation_id(), items})

  defp publish_decision(bot, item) do
    cast_board(bot, [item])
    assert_receive {:api, "sendMessage", params}
    request = :sys.get_state(bot).pending |> Map.values() |> hd()
    {params, request}
  end

  defp choice_buttons(params), do: params["reply_markup"]["inline_keyboard"] |> hd()

  defp show_owner_requests(bot, requests) do
    :sys.replace_state(bot, &%{&1 | owner_requests: fn -> {:ok, requests} end})
    GenServer.cast(bot, :owner_requests_changed)
  end

  defp show_legacy_operation(bot, result) do
    :sys.replace_state(bot, &%{&1 | legacy_operation: fn _id -> {:ok, result} end})
    GenServer.cast(bot, {:decision_operation, OperatorScope.observation_id(), result.operation_id})
  end

  defp owner_view(kind) do
    %{
      issue_id: "owner-issue",
      identifier: "ENG-8",
      address: %{"issue_id" => "owner-issue", "revision" => "exact"},
      status: :open,
      delivery: :live,
      answer_allowed: true,
      kind: kind,
      question: "Which policy should we use?",
      receipt: nil,
      recommended: "2",
      options: [
        %{id: "1", label: "First choice", description: "Do the first thing."},
        %{id: "2", label: "Second choice", description: "Do the second thing."}
      ]
    }
  end

  defp saved_owner(owner, source, answer), do: %{owner | status: :answer_saved, answer_allowed: false, receipt: %{id: "receipt", source: source, answer: answer}}

  defp written_reply(id, answer, chat), do: Map.put(message(answer, chat, chat), "reply_to_message", %{"message_id" => id})

  defp confirmed_legacy_entry(item, address) do
    %{
      "id" => address["operation_id"],
      "scope" => address["scope"],
      "address" => address,
      "item" => %{"id" => item.id, "identifier" => item.identifier, "workpad_updated_at" => item.workpad_updated_at},
      "decision" => Jason.decode!(Jason.encode!(item.decision)),
      "receipt_id" => "local-proof",
      "conflict" => false,
      "receipt" => %{"source" => "local browser operator", "answer" => "2", "recorded_at" => "2026-11-19T02:00:00Z"},
      "completed" => ["receipt", "labels", "workpad", "queue"]
    }
  end

  defp decision_item(count) do
    options =
      [
        %{id: "1", label: "Local accounts", description: "Use app-owned accounts and local storage. Email stays unverified; production setup remains separate."},
        %{id: "2", label: "Verified email", description: "Require email confirmation before entry. An approved delivery capability is needed first."},
        %{id: "3", label: "Ask for another approach", description: "Keep the issue parked while the squad proposes a different account boundary."}
      ]
      |> Enum.take(count)

    decision = %{id: "registration-policy-v1", question: "Which account policy should the first local version use?", options: options, recommended: "1", digest: "decision-digest"}

    board_item()
    |> Map.merge(%{
      decision: decision,
      decision_error: nil,
      decision_status: "waiting_for_owner",
      workpad_id: "workpad-one",
      workpad: "## Symphony Workpad\n- Decision status: waiting for owner\nExact question and options fixture."
    })
  end

  defp eventually(fun, attempts \\ 200)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, attempts) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(5)
          eventually(fun, attempts - 1)
        )
  end

  defp paired, do: %{"token" => @token, "username" => "factory_fixture_bot", "chat_id" => 7, "user_id" => 7}

  defp message(text, chat, user),
    do: %{"chat" => %{"id" => chat, "type" => "private"}, "from" => %{"id" => user}, "text" => text}

  defp callback(data, message_id, chat, user) do
    %{
      "id" => "callback",
      "data" => data,
      "from" => %{"id" => user},
      "message" => %{"message_id" => message_id, "chat" => %{"id" => chat, "type" => "private"}}
    }
  end

  defp board_item do
    OperatorBoard.work_item(%{
      "id" => "one",
      "identifier" => "DEMO-177",
      "title" => "Foundation",
      "updatedAt" => "revision",
      "url" => "https://linear.app/fixtures/issue/DEMO-177",
      "state" => %{"name" => "Backlog", "type" => "backlog"},
      "comments" => %{
        "nodes" => [%{"body" => "## Symphony Workpad\n- Stage: BLOCKED at E2E", "updatedAt" => "revision"}]
      }
    })
  end
end
