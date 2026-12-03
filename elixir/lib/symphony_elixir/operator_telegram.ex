defmodule SymphonyElixir.OperatorTelegram do
  @moduledoc """
  Outbound-only private Telegram alerts and checkpoint-bound operator buttons.
  """

  use GenServer
  require Logger

  alias SymphonyElixir.{Config, HttpServer, ManagedProject, OperatorBoard, OperatorDecision}
  alias SymphonyElixir.{OperatorOperations, OperatorScope, OperatorState, OperatorVerification}
  alias SymphonyElixir.{Orchestrator, PathSafety, Project, RunHistory}
  alias SymphonyElixirWeb.ObservabilityPubSub

  @type scope_id :: String.t() | :memory | nil
  @progress_limit 3
  @stale_owner_reply_errors ~w(stale_owner_request request_hold_changed invalid_owner_reply invalid_owner_choice)a
  defp help_text do
    """
    #{factory_name()} commands

    /progress
    See what the factory is working on, the latest saved step, and recent activity.

    /progress #{example_issue()}
    Check one issue. Replace #{example_issue()} with the issue number you want to see.

    /status
    See problems that need your attention and questions that need your answer.

    /intake
    Check whether new work can start. Use the buttons to pause or resume it.

    /test
    Try the answer buttons on a practice question.

    /help
    Show this list of commands.

    /start
    Connect your private chat using the pairing link on your Mac dashboard.
    """
  end

  @spec start_link(keyword()) :: GenServer.on_start() | :ignore
  def start_link(opts \\ []) do
    if Keyword.has_key?(opts, :credentials_path) or
         (HttpServer.operator_enabled?() and Config.settings!().tracker.kind != "memory") do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @spec snapshot(GenServer.server(), scope_id()) :: map()
  def snapshot(server \\ __MODULE__, scope \\ OperatorScope.observation_id()) do
    GenServer.call(server, {:settings, scope, :snapshot})
  catch
    :exit, _ -> unavailable_snapshot()
  end

  @spec setup(GenServer.server(), String.t(), scope_id()) :: :ok | {:error, atom()}
  def setup(server, token, scope \\ OperatorScope.observation_id()) do
    GenServer.call(server, {:settings, scope, {:setup, token}}, 30_000)
  catch
    :exit, _ -> {:error, :telegram_unavailable}
  end

  @spec renew_pairing(GenServer.server(), scope_id()) :: :ok | {:error, atom()}
  def renew_pairing(server \\ __MODULE__, scope \\ OperatorScope.observation_id()),
    do: GenServer.call(server, {:settings, scope, :renew_pairing})

  @spec test_question(GenServer.server(), scope_id()) :: :ok | {:error, atom()}
  def test_question(server \\ __MODULE__, scope \\ OperatorScope.observation_id()) do
    GenServer.call(server, {:settings, scope, :test_question}, 30_000)
  catch
    :exit, _ -> {:error, :telegram_unavailable}
  end

  @spec delivery_finished(scope_id(), String.t(), GenServer.server()) :: {:ok, integer()} | {:error, atom()}
  def delivery_finished(scope, text, server \\ __MODULE__) do
    GenServer.call(server, {:settings, scope, {:delivery_finished, text}}, 30_000)
  catch
    :exit, {:noproc, _} -> {:error, :telegram_unavailable}
    :exit, _ -> {:error, :delivery_unconfirmed}
  end

  @spec notify([map()]) :: :ok
  def notify(items) do
    notify_scoped(OperatorScope.observation_id(), items)
  end

  @spec notify_scoped(scope_id(), [map()]) :: :ok
  def notify_scoped(scope_id, items) do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, {:scoped_board, scope_id, items})
    :ok
  end

  @spec owner_requests_changed() :: :ok
  def owner_requests_changed do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, :owner_requests_changed)
    :ok
  end

  @spec decision_operation(map()) :: :ok
  def decision_operation(%{operation_id: id, address: %{"scope" => scope}}) do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, {:decision_operation, scope, id})
    :ok
  end

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :credentials_path, default_path())
    send(self(), :poll)

    {:ok,
     %{
       scope_id: OperatorScope.observation_id(),
       path: path,
       credentials: read_credentials(path),
       request: Keyword.get(opts, :request, &request/3),
       operate: Keyword.get(opts, :operate),
       resume: Keyword.get(opts, :resume),
       decide: Keyword.get(opts, :decide),
       legacy_operation: Keyword.get(opts, :legacy_operation),
       owner_requests: Keyword.get(opts, :owner_requests),
       reply_owner: Keyword.get(opts, :reply_owner, &Orchestrator.operator_control(Orchestrator, :request_reply, &1)),
       poll: nil,
       offset: nil,
       pending: %{},
       decisions: %{},
       answered: %{},
       last_test: nil,
       seen: %{},
       owner_seen: %{},
       legacy_seen: %{},
       legacy_watched: MapSet.new(),
       pairing_epoch: make_ref(),
       items: [],
       error: nil
     }}
  end

  @impl true
  def handle_call({:settings, scope, action}, _from, state) do
    {active?, state} = scoped_state(state)

    cond do
      not active? or scope != state.scope_id ->
        {:reply, unavailable_setting(action), state}

      not setting_allowed?(action) ->
        {:reply, {:error, :externally_managed}, state}

      true ->
        handle_setting(action, state)
    end
  end

  defp setting_allowed?(action) when action in [:snapshot, :test_question], do: true
  defp setting_allowed?({:delivery_finished, _}), do: not Config.external_observer?()
  defp setting_allowed?(_), do: not Config.external_observer?() and not ManagedProject.managed?()

  defp unavailable_setting(:snapshot), do: unavailable_snapshot()
  defp unavailable_setting(_action), do: {:error, :scope_unavailable}
  defp unavailable_snapshot, do: %{status: "unavailable", pairing_url: nil, error: nil}

  defp handle_setting({:delivery_finished, text}, %{credentials: %{"chat_id" => chat}} = state) when is_integer(chat) do
    case send_text(state, text) do
      {:ok, %{"message_id" => id}} when is_integer(id) -> {:reply, {:ok, id}, state}
      {:error, reason} when reason in [:scope_unavailable, :telegram_rejected] -> {:reply, {:error, reason}, state}
      _ -> {:reply, {:error, :delivery_unconfirmed}, state}
    end
  end

  defp handle_setting({:delivery_finished, _}, state), do: {:reply, {:error, :unpaired}, state}

  defp handle_setting(:snapshot, state) do
    credentials = state.credentials

    status =
      cond do
        credentials == nil -> "not connected"
        credentials["chat_id"] -> "connected"
        true -> "waiting for private pairing"
      end

    pairing =
      if credentials && credentials["pair_code"],
        do: "https://t.me/#{credentials["username"]}?start=#{credentials["pair_code"]}"

    summary = %{status: status, pairing_url: pairing, error: state.error, last_test: state.last_test}
    summary = if Map.has_key?(credentials || %{}, "shared_receiver"), do: Map.put(summary, :shared, true), else: summary
    {:reply, summary, state}
  end

  defp handle_setting({:setup, token}, state) do
    with true <- state.credentials == nil and not File.exists?(state.path),
         true <- is_binary(token) and Regex.match?(~r/\A\d+:[A-Za-z0-9_-]{20,200}\z/, token),
         {:ok, %{"username" => username}} when is_binary(username) <- scoped_request(state, token, "getMe", %{}),
         credentials = %{
           "token" => token,
           "username" => username,
           "pair_code" => random_id(),
           "pair_expires" => System.system_time(:second) + 900
         },
         :ok <- save_credentials(state, credentials) do
      send(self(), :poll)
      {:reply, :ok, %{state | credentials: credentials, error: nil}}
    else
      _ -> {:reply, {:error, :telegram_setup_failed}, state}
    end
  end

  defp handle_setting(:renew_pairing, %{credentials: %{"shared_receiver" => _}} = state),
    do: {:reply, {:error, :shared_pairing}, state}

  defp handle_setting(:renew_pairing, %{credentials: %{} = credentials} = state) do
    credentials = Map.drop(credentials, ["chat_id", "user_id"]) |> Map.merge(%{"pair_code" => random_id(), "pair_expires" => System.system_time(:second) + 900})

    case save_credentials(state, credentials) do
      :ok ->
        {:reply, :ok, reset_conversation(%{state | credentials: credentials})}

      _ ->
        {:reply, {:error, :credential_write_failed}, state}
    end
  end

  defp handle_setting(:renew_pairing, state), do: {:reply, {:error, :pairing_unavailable}, state}

  defp handle_setting(:test_question, state) do
    {result, state} = offer_test_question(state)
    {:reply, result, state}
  end

  @impl true
  def handle_cast({:scoped_board, scope_id, items}, state) do
    {active?, state} = scoped_state(state)

    if active? and scope_id == state.scope_id,
      do: {:noreply, publish_attention(%{state | items: items})},
      else: {:noreply, state}
  end

  def handle_cast(:owner_requests_changed, state), do: {:noreply, refresh_owner_requests(state)}

  def handle_cast({:decision_operation, scope, id}, %{credentials: %{"chat_id" => _}} = state) do
    {active?, state} = scoped_state(state)

    if active? and scope == state.scope_id and MapSet.member?(state.legacy_watched, id),
      do: {:noreply, refresh_legacy_operation(state, id)},
      else: {:noreply, state}
  end

  def handle_cast({:decision_operation, _scope, _id}, state), do: {:noreply, state}

  def handle_cast({:verification, scope, identifier, result}, %{credentials: %{"chat_id" => _}} = state) do
    {active?, state} = scoped_state(state)

    if active? and scope == state.scope_id,
      do: {:noreply, announce_verification(state, identifier, result)},
      else: {:noreply, state}
  end

  def handle_cast({:verification, _scope, _identifier, _result}, state), do: {:noreply, state}

  defp announce_verification(state, identifier, result) do
    send_text(state, "#{identifier}: " <> verification_message(result))
    ids = for item <- state.items, item.identifier == identifier, do: item.id
    items = update_verification(state.items, identifier, result)
    publish_attention(%{state | items: items, seen: Map.drop(state.seen, ids)})
  end

  defp verification_message({:ok, %{"status" => "passed"}}),
    do: "The browser tests passed on this Mac. If the blocker is resolved, review the return to Todo below."

  defp verification_message({:ok, %{"status" => "stale"}}),
    do: "The source changed during the check. Run the browser tests again when the workspace is idle."

  defp verification_message({:ok, %{"status" => "failed"}}),
    do: "The browser tests failed. Open Verification output on the dashboard to see what failed."

  defp verification_message(_result), do: "The browser check could not finish. Open the dashboard to inspect the workspace."

  defp update_verification(items, identifier, {:ok, receipt}) do
    Enum.map(items, fn item ->
      if item.identifier == identifier, do: Map.put(item, :verification, receipt), else: item
    end)
  end

  defp update_verification(items, _identifier, _result), do: items

  @impl true
  def handle_info(:poll, %{poll: nil, credentials: %{"token" => token}} = state) do
    case scoped_state(state) do
      {true, state} -> {:noreply, start_poll(state, token)}
      {false, state} -> poll_later(state)
    end
  end

  def handle_info(:poll, %{poll: nil} = state), do: poll_later(state)

  def handle_info(:poll, state), do: {:noreply, state}

  def handle_info({reference, {:ok, updates}}, %{poll: %{ref: reference}} = state) when is_list(updates) do
    Process.demonitor(reference, [:flush])
    state = Enum.reduce_while(updates, %{state | poll: nil, error: nil}, &handle_update/2) |> after_poll()
    Process.send_after(self(), :poll, if(state.error, do: 5_000, else: 500))
    {:noreply, state}
  end

  def handle_info({reference, _result}, %{poll: %{ref: reference}} = state) do
    Process.demonitor(reference, [:flush])
    Process.send_after(self(), :poll, 10_000)
    {:noreply, %{state | poll: nil, error: "Telegram is unreachable; dashboard controls remain available."}}
  end

  def handle_info({:DOWN, reference, :process, _pid, _reason}, %{poll: %{ref: reference}} = state) do
    Process.send_after(self(), :poll, 10_000)
    {:noreply, %{state | poll: nil, error: "Telegram polling failed; dashboard controls remain available."}}
  end

  def handle_info({reference, result}, %{decisions: decisions} = state) when is_map_key(decisions, reference) do
    Process.demonitor(reference, [:flush])
    finish_decision(reference, result, state)
  end

  def handle_info({:DOWN, reference, :process, _pid, _reason}, %{decisions: decisions} = state)
      when is_map_key(decisions, reference) do
    finish_decision(reference, {:error, :decision_task_failed}, state)
  end

  defp poll_later(state) do
    Process.send_after(self(), :poll, 5_000)
    {:noreply, state}
  end

  defp start_poll(state, token) do
    params = %{"offset" => state.offset, "timeout" => 20, "allowed_updates" => ["message", "callback_query"]}

    task =
      Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn ->
        scoped_request(state, token, "getUpdates", params)
      end)

    %{state | poll: task}
  end

  defp after_poll(state) do
    case scoped_state(state) do
      {true, state} -> state |> publish_attention() |> refresh_owner_requests()
      {false, state} -> state
    end
  end

  @impl true
  def terminate(_reason, state) do
    if state.poll, do: Task.shutdown(state.poll, :brutal_kill)
    Enum.each(state.decisions, fn {_ref, decision} -> Task.shutdown(decision.task, :brutal_kill) end)
    :ok
  end

  @impl true
  def format_status(status), do: status |> Map.replace(:state, :redacted) |> Map.replace(:message, :redacted)

  defp handle_update(%{"update_id" => id} = update, state) when is_integer(id) do
    if state.offset && id < state.offset do
      {:cont, state}
    else
      case process_update(update, state) do
        {:retry, state} ->
          notice = "An owner reply is still queued. Check its status in the dashboard."
          {:halt, %{state | error: notice}}

        state ->
          {:cont, %{state | offset: id + 1}}
      end
    end
  end

  defp handle_update(_update, state), do: {:cont, state}

  defp process_update(%{"symphony_owner_binding" => binding} = update, state) when is_map(binding) do
    if ManagedProject.managed?() and active_scope?(state) do
      handle_bound_owner_reply(update, binding, state)
    else
      {:retry, state}
    end
  end

  defp process_update(update, state) do
    cond do
      not active_scope?(state) -> reset_conversation(state)
      is_map(update["message"]) -> handle_message(update["message"], state)
      is_map(update["callback_query"]) -> handle_callback(update["callback_query"], state)
      true -> state
    end
  end

  defp handle_bound_owner_reply(update, binding, state) do
    case bound_answer(update, binding, state.credentials) do
      {:ok, kind, answer} ->
        case save_bound_answer(state, binding, kind, answer) do
          :saved -> confirm_bound_reply(update, state)
          :stale -> stale_bound_reply(update, binding, state)
          :unconfirmed -> {:retry, state}
        end

      :ignored ->
        state
    end
  end

  defp bound_answer(%{"callback_query" => callback}, %{"message_id" => id, "nonce" => nonce}, credentials) do
    with %{"message" => %{"message_id" => ^id, "chat" => chat}, "from" => sender, "data" => data}
         when is_binary(data) <- callback,
         true <- paired_owner?(chat, sender, credentials),
         ["owner_" <> option, ^nonce] <- String.split(data, ":", parts: 2) do
      {:ok, :numbered, option}
    else
      _ -> :ignored
    end
  end

  defp bound_answer(%{"message" => message}, %{"message_id" => id}, credentials) do
    with %{"reply_to_message" => %{"message_id" => ^id}, "chat" => chat, "from" => sender, "text" => answer}
         when is_binary(answer) <- message,
         true <- paired_owner?(chat, sender, credentials) do
      {:ok, :written, answer}
    else
      _ -> :ignored
    end
  end

  defp bound_answer(_update, _binding, _credentials), do: :ignored

  defp paired_owner?(%{"type" => "private", "id" => chat}, %{"id" => user}, credentials) when is_integer(chat) and chat == user,
    do: chat == credentials["chat_id"] and user == credentials["user_id"]

  defp paired_owner?(_chat, _sender, _credentials), do: false

  defp save_bound_answer(state, binding, kind, answer) do
    with expires when is_integer(expires) <- binding["expires"],
         true <- expires >= System.system_time(:second),
         {:ok, requests} <- fetch_owner_requests(state),
         request when is_map(request) <- bound_request(requests, binding, kind) do
      save_current_bound_answer(state, request, answer)
    else
      {:error, _} -> :unconfirmed
      _ -> :stale
    end
  end

  defp bound_request(requests, binding, kind) do
    Enum.find_value(requests, fn {_id, request} ->
      address = request.address

      if request.kind == kind and address["attempt_id"] == binding["attempt_id"] and address["request_id"] == binding["request_id"] and
           address["revision"] == binding["request_revision"] do
        request
      end
    end)
  end

  defp save_current_bound_answer(_state, %{receipt: receipt}, _answer) when is_map(receipt), do: :saved

  defp save_current_bound_answer(state, %{answer_allowed: true, address: address}, answer) do
    case state.reply_owner.(owner_reply_params(state, address, answer)) do
      {:ok, _} ->
        :saved

      {:error, reason} when reason in @stale_owner_reply_errors ->
        :stale

      _ ->
        :unconfirmed
    end
  end

  defp save_current_bound_answer(_state, _request, _answer), do: :stale

  defp confirm_bound_reply(%{"callback_query" => %{"id" => id}}, state) do
    scoped_request(state, state.credentials["token"], "answerCallbackQuery", %{
      "callback_query_id" => id,
      "text" => "This question has a saved answer. Send /status to review it."
    })

    state
  end

  defp confirm_bound_reply(_update, state), do: state

  defp stale_bound_reply(update, binding, state) do
    Logger.info("managed_telegram_reply outcome=stale message_id=#{binding["message_id"]}")

    case update do
      %{"callback_query" => callback} -> reject_callback(callback, state)
      _ -> reply(state, "That question changed or expired. Send /status for the current question.")
    end
  end

  defp handle_message(
         %{"chat" => %{"type" => "private", "id" => chat}, "from" => %{"id" => user}, "text" => text} = message,
         state
       )
       when chat == user and is_binary(text) do
    credentials = state.credentials

    cond do
      valid_pairing?(credentials, text) ->
        complete_pairing(state, chat, user)

      credentials["chat_id"] == chat and credentials["user_id"] == user ->
        handle_paired_message(state, message, text)

      true ->
        state
    end
  end

  defp handle_message(_message, state), do: state

  defp complete_pairing(state, chat, user) do
    paired =
      state.credentials
      |> Map.drop(["pair_code", "pair_expires"])
      |> Map.merge(%{"chat_id" => chat, "user_id" => user})

    case save_credentials(state, paired) do
      :ok -> reply(%{state | credentials: paired}, "Connected to #{factory_name()}. Send /help to see what you can do.")
      _ -> state
    end
  end

  defp handle_paired_message(state, message, text) do
    case get_in(message, ["reply_to_message", "message_id"]) do
      id when is_integer(id) -> handle_written_reply(state, id, text)
      _ -> handle_command(text, state)
    end
  end

  defp handle_written_reply(state, message_id, answer) do
    now = System.system_time(:second)

    case Enum.find(state.pending, fn {_nonce, request} ->
           Map.get(request, :owner_kind) == :written and request.message_id == message_id and request.expires >= now
         end) do
      {_nonce, request} -> start_owner_reply(state, request, answer)
      _ -> handle_command(answer, state)
    end
  end

  defp handle_command(text, state) do
    case String.split(text, ~r/\s+/, parts: 2, trim: true) do
      ["/help"] -> reply(state, help_text())
      ["/progress"] -> send_progress(state, nil)
      ["/progress", identifier] -> send_issue_progress(state, identifier)
      ["/status"] -> send_status(state)
      ["/intake"] -> send_intake_status(state)
      ["/test"] -> offer_test_question(state) |> elem(1)
      _ -> state
    end
  end

  defp reply(state, text) do
    send_text(state, text)
    state
  end

  defp send_issue_progress(state, identifier) do
    identifier = identifier |> String.trim() |> String.upcase()

    if Regex.match?(~r/\A[A-Z][A-Z0-9_-]{0,31}-[0-9]{1,10}\z/, identifier) do
      send_progress(state, identifier)
    else
      reply(state, "Send /progress to see current work, or add an issue number like /progress #{example_issue()}.")
    end
  end

  defp send_progress(state, identifier) do
    text =
      case Orchestrator.scoped_snapshot(Orchestrator, 2_000, state.scope_id) do
        %{running: running, retrying: retrying, blocked: blocked} ->
          entries = Enum.map(running, &{:running, &1}) ++ Enum.map(retrying, &{:retrying, &1}) ++ Enum.map(blocked, &{:blocked, &1})
          progress_report(identifier, entries, OperatorBoard.snapshot_for(state.scope_id), state.scope_id)

        _ ->
          "The live work status is unavailable right now. Try /progress again in a moment."
      end

    text = "#{factory_name()} progress\n\n" <> text

    if telegram_text_fits?(text) do
      reply(state, text)
    else
      reply(state, "The progress report is too long for one message. Open the dashboard or check one issue with /progress #{example_issue()}.")
    end
  end

  defp progress_report(nil, [], _board, _scope) do
    "No issues are running or waiting to retry. Send /status to see questions or problems that need your attention."
  end

  defp progress_report(nil, entries, board, scope) do
    {shown, remaining} = Enum.split(entries, @progress_limit)
    text = Enum.map_join(shown, "\n\n", &progress_entry(&1, board, scope))

    if remaining == [],
      do: text,
      else: text <> "\n\n#{length(remaining)} more issues have worker activity. Use /progress with an issue number to check one."
  end

  defp progress_report(identifier, entries, board, scope) do
    case Enum.find(entries, fn {_kind, entry} -> entry.identifier == identifier end) do
      nil -> saved_issue_progress(identifier, board)
      entry -> progress_entry(entry, board, scope)
    end
  end

  defp saved_issue_progress(identifier, %{error: nil, updated_at: updated_at, issues: issues}) when is_binary(updated_at) do
    case Enum.find(issues, &(&1.identifier == identifier)) do
      nil -> "I could not find #{identifier} in this Linear project. Check the issue number and try again."
      item -> progress_issue(identifier, item, "No worker is running on this issue. Its status in Linear is #{progress_value(item.state)}.")
    end
  end

  defp saved_issue_progress(identifier, _board),
    do: "I could not read the saved progress for #{identifier}. Try again after the dashboard refreshes."

  defp progress_entry({kind, entry}, board, scope) do
    item = Enum.find(board.issues, &(&1.id == entry.issue_id))
    progress_issue(entry.identifier || "Issue", item, worker_progress(kind, entry, scope))
  end

  defp progress_issue(identifier, nil, activity),
    do: "#{identifier}\n#{activity}\nThe saved issue details are unavailable."

  defp progress_issue(identifier, item, activity) do
    [
      "#{identifier} · #{progress_value(item.title)}",
      progress_line("Part of", get_in(item, [:milestone, :name])),
      activity,
      progress_line("Last saved stage", item.stage),
      progress_line("Next saved step", item.next_action),
      if(needs_attention?(item), do: "This issue needs your attention. Send /status to see what you can do.")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp worker_progress(:running, entry, scope),
    do: "A worker has been running for #{progress_duration(entry.runtime_seconds)}.\n#{latest_progress_activity(entry, scope)}"

  defp worker_progress(:retrying, entry, _scope), do: "Waiting to try again. Attempt #{entry.attempt} is queued."
  defp worker_progress(:blocked, _entry, _scope), do: "This run stopped and needs attention. Open the dashboard to see why."

  defp latest_progress_activity(entry, scope) do
    sessions = progress_sessions(entry.identifier, scope).sessions
    run = Enum.find(sessions, &(&1.issue_id == entry.issue_id and &1.status == "running"))

    with %{id: id} <- run,
         [%{title: title, at: at}] when is_binary(at) <- progress_events(id, scope).events,
         {:ok, timestamp, _offset} <- DateTime.from_iso8601(at) do
      "Latest activity\n#{progress_value(title)} (#{progress_age(timestamp)} ago)"
    else
      _ -> last_worker_update(entry.last_codex_timestamp)
    end
  end

  defp progress_sessions(identifier, :memory), do: RunHistory.sessions(identifier)
  defp progress_sessions(identifier, scope), do: RunHistory.project_sessions(identifier, RunHistory, scope)
  defp progress_events(id, :memory), do: RunHistory.events(id, limit: 1)
  defp progress_events(id, scope), do: RunHistory.project_events(scope_id: scope, run_id: id, limit: 1)

  defp last_worker_update(%DateTime{} = timestamp), do: "The worker last reported activity #{progress_age(timestamp)} ago."
  defp last_worker_update(_timestamp), do: "Waiting for the first recorded worker update."

  defp progress_age(timestamp), do: DateTime.utc_now() |> DateTime.diff(timestamp) |> max(0) |> progress_duration()

  defp progress_duration(seconds) do
    minutes = div(seconds, 60)

    if minutes >= 60,
      do: "#{div(minutes, 60)}h #{rem(minutes, 60)}m",
      else: "#{minutes}m #{rem(seconds, 60)}s"
  end

  defp progress_line(_label, nil), do: nil
  defp progress_line(label, value), do: "#{label}\n#{progress_value(value)}"

  defp progress_value(value) do
    text = value |> RunHistory.safe_text() |> String.replace(~r/\s+/, " ") |> String.trim()
    if String.length(text) > 160, do: String.slice(text, 0, 159) <> "…", else: text
  end

  defp offer_test_question(%{credentials: %{"chat_id" => _chat, "user_id" => _user}} = state) do
    nonce = random_id()
    {old, pending} = Enum.split_with(state.pending, fn {_nonce, request} -> Map.get(request, :test_question, false) end)
    Enum.each(old, fn {_nonce, request} -> clear_keyboard(state, request.message_id) end)
    state = %{state | pending: Map.new(pending)}

    text = """
    TEST ONLY: Try the Telegram answer buttons

    Does this test question reach your phone?

    Option 1: Accept test
    Record that you accepted this test. No Linear issue, intake setting, or project work will change.

    Option 2: Decline test
    Record that you declined this test. No Linear issue, intake setting, or project work will change.

    Tap one option. The result will appear on the dashboard.
    """

    buttons = [[%{"text" => "Option 1", "callback_data" => "test_accept:" <> nonce}, %{"text" => "Option 2", "callback_data" => "test_decline:" <> nonce}]]

    case send_text(state, text, %{"reply_markup" => %{"inline_keyboard" => buttons}}, %{"request_id" => nonce}) do
      {:ok, %{"message_id" => message_id}} ->
        expires = System.system_time(:second) + 900
        actions = ["test_accept", "test_decline"]
        request = %{test_question: true, message_id: message_id, expires: expires, actions: actions}
        state = %{state | pending: Map.put(state.pending, nonce, request)} |> test_status("pending")
        {:ok, state}

      _ ->
        {{:error, :test_question_failed}, state}
    end
  end

  defp offer_test_question(state), do: {{:error, :telegram_not_paired}, state}

  defp test_status(state, status) do
    last_test = %{status: status, at: DateTime.utc_now() |> DateTime.to_iso8601()}
    ObservabilityPubSub.broadcast_update()
    %{state | last_test: last_test}
  end

  defp send_intake_status(state) do
    case Orchestrator.scoped_snapshot(Orchestrator, 5_000, state.scope_id) do
      %{operator: %{paused: true, error: nil}} ->
        offer_intake_action(state, true, "intake_review", "Review resume intake", "New work is paused. Issues already running can finish. Resume intake to let ready issues start.")

      %{operator: %{paused: false, error: nil}} ->
        offer_intake_action(state, false, "pause", "Pause intake", "New work can start. Ready issues will start when a worker is free.")

      _ ->
        reply(state, "I could not check whether new work can start. Open the dashboard to check the intake setting.")
    end
  end

  defp offer_intake_action(state, paused, action, label, text) do
    nonce = random_id()
    keyboard = %{"inline_keyboard" => [[%{"text" => label, "callback_data" => action <> ":" <> nonce}]]}

    case send_text(state, text, %{"reply_markup" => keyboard}, %{"request_id" => nonce}) do
      {:ok, %{"message_id" => id}} ->
        expires = System.system_time(:second) + 300
        request = %{intake_paused: paused, message_id: id, expires: expires, actions: [action]}
        pending = Map.reject(state.pending, fn {_nonce, record} -> Map.has_key?(record, :intake_paused) end)
        %{state | pending: Map.put(pending, nonce, request)}

      _ ->
        state
    end
  end

  defp send_status(state) do
    state = %{state | owner_seen: %{}, legacy_seen: %{}} |> refresh_owner_requests() |> recent_legacy_results()

    case OperatorBoard.snapshot_for(state.scope_id) do
      %{error: nil, updated_at: updated_at, issues: issues} when is_binary(updated_at) ->
        if not Enum.any?(issues, &needs_attention?/1),
          do: send_text(state, "No saved questions or problems need your attention. Send /progress to see current work.")

        if map_size(state.decisions) > 0, do: send_text(state, "Your answer is still being recorded. I will send the result here.")
        items = Enum.map(issues, &mark_recovery(&1, state.answered))
        recovering = for %{decision_recovery: true, id: id} <- items, do: id
        refreshed = publish_attention(%{state | items: items, seen: %{}, answered: Map.drop(state.answered, recovering)})
        %{refreshed | answered: state.answered}

      _ ->
        reply(state, "I could not read the saved questions and problems from Linear. Refresh the dashboard and try /status again.")
    end
  end

  defp mark_recovery(%{id: id, decision: %{digest: digest}} = item, answered),
    do: Map.put(item, :decision_recovery, answered[id] == digest)

  defp mark_recovery(item, _answered), do: item

  defp valid_pairing?(credentials, text) do
    is_binary(credentials["pair_code"]) and text == "/start " <> credentials["pair_code"] and
      is_integer(credentials["pair_expires"]) and credentials["pair_expires"] >= System.system_time(:second)
  end

  defp publish_attention(%{credentials: %{"chat_id" => _}} = state) do
    now = System.system_time(:second)
    pending = Map.reject(state.pending, fn {_nonce, request} -> request.expires < now end)
    items = if Config.external_observer?(), do: [], else: Enum.filter(state.items, &needs_attention?/1)
    state = %{state | pending: pending, seen: Map.take(state.seen, Enum.map(items, & &1.id))}

    Enum.reduce(items, state, &publish_item/2)
  end

  defp publish_attention(state), do: state

  defp publish_item(item, state) do
    signature = item_signature(item)

    if state.seen[item.id] == signature or decision_consumed?(item, state) do
      state
    else
      send_item(item, signature, state)
    end
  end

  defp send_item(item, signature, state) do
    operation_id = legacy_operation_id(item, state.scope_id)

    case operation_id && get_legacy_operation(state, operation_id) do
      {:ok, result} ->
        state = %{state | seen: Map.put(state.seen, item.id, signature)}
        publish_legacy_result(state, result)

      _ ->
        send_checkpoint(item, signature, operation_id, state)
    end
  end

  defp legacy_operation_id(item, scope) do
    case OperatorDecision.address(item, decision_scope_opts(scope)) do
      {:ok, address} -> address["operation_id"]
      _ -> nil
    end
  end

  defp send_checkpoint(item, signature, operation_id, state) do
    nonce = random_id()
    {text, rows, actions, decision} = item_message(item, nonce)
    link = if item.url, do: [[%{"text" => "Inspect issue in Linear", "url" => item.url}]], else: []
    keyboard = %{"inline_keyboard" => rows ++ link}
    state = invalidate_issue_buttons(state, item.id)

    case send_text(state, text, %{"reply_markup" => keyboard}, %{"request_id" => nonce}) do
      {:ok, %{"message_id" => message_id}} ->
        request = checkpoint_request(item, message_id, actions, 900) |> Map.merge(%{decision: decision, operation_id: operation_id})
        pending = if actions == [], do: state.pending, else: Map.put(state.pending, nonce, request)
        watched = if operation_id != nil, do: MapSet.put(state.legacy_watched, operation_id), else: state.legacy_watched
        %{state | pending: pending, seen: Map.put(state.seen, item.id, signature), legacy_watched: watched}

      _ ->
        state
    end
  end

  defp item_message(item, nonce) do
    if pending_owner_decision?(item) do
      decision_message(item, nonce)
    else
      {host_rows, host_actions} = host_buttons(nonce)
      rows = host_rows ++ [[%{"text" => "Review return to Todo", "callback_data" => "resume:" <> nonce}]]
      text = String.slice("#{item.identifier}: #{item.title}\n\n" <> attention_message(item), 0, 3_800)
      {text, rows, host_actions ++ ["resume"], nil}
    end
  end

  defp decision_message(item, nonce) do
    if Map.get(item, :state_type) == "backlog" or item.state == "Backlog" do
      ready_decision_message(item, nonce)
    else
      decision_unavailable(item, [], [], "The options will appear after the worker saves this decision in Backlog.")
    end
  end

  defp ready_decision_message(item, nonce) do
    decision = Map.get(item, :decision)
    {host_rows, host_actions} = if item.host_receipt_required, do: host_buttons(nonce), else: {[], []}

    if valid_decision?(decision) and Map.get(item, :decision_error) == nil do
      text = decision_text(item, decision)

      if telegram_text_fits?(text) do
        choices = Enum.map(decision.options, &%{"text" => "Option #{&1.id}", "callback_data" => "option_#{&1.id}:#{nonce}"})
        actions = Enum.map(decision.options, &"option_#{&1.id}") ++ host_actions
        {text, [choices] ++ host_rows, actions, decision}
      else
        decision_unavailable(item, host_rows, host_actions, "The complete question and options are too long for one Telegram message.")
      end
    else
      decision_unavailable(item, host_rows, host_actions, "This saved question does not yet have a valid set of options.")
    end
  end

  defp decision_unavailable(item, rows, actions, reason) do
    text = "#{item.identifier}: Owner decision needed\n\n#{reason}\nOpen the local dashboard to review the full question and available actions."
    {text, rows, actions, nil}
  end

  defp decision_text(item, decision) do
    options = Enum.map_join(decision.options, "\n\n", &"Option #{&1.id}: #{&1.label}\n#{&1.description}")
    recommended = if Map.get(decision, :recommended), do: "\n\nRecommended: Option #{decision.recommended}.", else: ""

    recovery =
      if Map.get(item, :decision_recovery, false),
        do: "An answer is already recorded. Choose that same option to retry applying it. A different option cannot replace it.\n\n",
        else: ""

    "#{item.identifier}: #{item.title}\n\n#{recovery}#{decision.question}\n\n#{options}#{recommended}" <>
      "\n\nChoose one option below. Your answer will be saved for this exact question."
  end

  defp valid_decision?(%{id: id, question: question, options: options, digest: digest} = decision) do
    Enum.all?([id, question, digest], &present_text?/1) and valid_options?(options) and
      valid_recommendation?(options, Map.get(decision, :recommended))
  end

  defp valid_decision?(_decision), do: false

  defp valid_option?(%{id: id, label: label, description: description}, index),
    do: id == Integer.to_string(index) and present_text?(label) and present_text?(description)

  defp valid_option?(_option, _index), do: false

  defp valid_options?(options) when is_list(options) and length(options) in [2, 3],
    do: Enum.with_index(options, 1) |> Enum.all?(fn {option, index} -> valid_option?(option, index) end)

  defp valid_options?(_options), do: false
  defp valid_recommendation?(_options, nil), do: true
  defp valid_recommendation?(options, recommended), do: Enum.any?(options, &(&1.id == recommended))
  defp present_text?(value), do: is_binary(value) and String.trim(value) != ""

  defp telegram_text_fits?(text),
    do: String.valid?(text) and byte_size(:unicode.characters_to_binary(text, :utf8, {:utf16, :little})) <= 7_600

  defp host_buttons(nonce) do
    pause = %{"text" => "Pause intake", "callback_data" => "pause:" <> nonce}

    if OperatorVerification.available?() do
      {[[pause, %{"text" => "Run browser tests on Mac", "callback_data" => "verify:" <> nonce}]], ["pause", "verify"]}
    else
      {[[pause]], ["pause"]}
    end
  end

  defp needs_attention?(item), do: item.attention or pending_owner_decision?(item)

  defp pending_owner_decision?(item),
    do: Map.get(item, :decision_status) == "waiting_for_owner" and item.state not in Config.settings!().tracker.terminal_states

  defp item_signature(item) do
    value =
      if pending_owner_decision?(item),
        do: {Map.get(item, :decision), item.revision, item.workpad_updated_at, workpad_digest(item)},
        else: {item.stage, item.blocker}

    :crypto.hash(:sha256, :erlang.term_to_binary(value))
  end

  defp workpad_digest(item), do: :crypto.hash(:sha256, Map.get(item, :workpad, ""))

  defp decision_consumed?(%{decision: %{digest: digest}, id: id}, state) do
    state.answered[id] == digest or
      Enum.any?(state.decisions, fn
        {_ref, %{id: ^id, digest: ^digest}} -> true
        _ -> false
      end)
  end

  defp decision_consumed?(_item, _state), do: false

  defp attention_message(%{host_receipt_required: true, verification: %{"status" => "passed"}}) do
    "The browser tests passed on this Mac for the saved source. Choose Review return to Todo when the issue is ready. Send /intake to control when work starts."
  end

  defp attention_message(%{host_receipt_required: true}) do
    if OperatorVerification.available?(),
      do: "Chromium could not start inside the test agent's sandbox. Tap Run browser tests on Mac. The bot will pause intake and run the tests if no agents are running.",
      else: "The issue requires host verification. Add a host verification command to this project's profile to run browser tests here."
  end

  defp attention_message(item) do
    "#{item.stage}\n\n#{item.next_action || item.blocker || "Open the saved workpad to see what is needed."}"
  end

  defp refresh_owner_requests(%{credentials: %{"chat_id" => _}} = state) do
    case scoped_state(state) do
      {true, state} -> read_owner_requests(state)
      {false, state} -> state
    end
  end

  defp refresh_owner_requests(state), do: state

  defp read_owner_requests(state) do
    case fetch_owner_requests(state) do
      {:ok, requests} -> publish_owner_requests(state, requests)
      _ -> state
    end
  end

  defp fetch_owner_requests(%{owner_requests: reader}) when is_function(reader, 0), do: reader.()

  defp fetch_owner_requests(state) do
    params = %{"expected_scope" => state.scope_id}

    with {:ok, %{requests: requests}} <- Orchestrator.operator_control(Orchestrator, :request_list, params) do
      {:ok, requests}
    end
  end

  defp refresh_legacy_operation(state, id) do
    case get_legacy_operation(state, id) do
      {:ok, result} -> publish_legacy_result(state, result)
      _ -> state
    end
  end

  defp get_legacy_operation(%{legacy_operation: reader}, id) when is_function(reader, 1), do: reader.(id)
  defp get_legacy_operation(state, id), do: OperatorDecision.operation(id, decision_scope_opts(state.scope_id))

  defp publish_owner_requests(state, requests), do: Enum.reduce(requests, state, &publish_owner_request/2)

  defp publish_owner_request({id, request}, state) do
    signature = {request.address, request.status, request.receipt}

    if state.owner_seen[id] == signature do
      state
    else
      state = invalidate_buttons(state, &(Map.get(&1, :owner_issue_id) == id))

      case send_owner_request(state, request) do
        {:ok, next} -> %{next | owner_seen: Map.put(next.owner_seen, id, signature)}
        :error -> state
      end
    end
  end

  defp send_owner_request(state, %{receipt: %{} = receipt} = request) do
    selected = if request.kind == :numbered, do: option_label(request.options, receipt.answer), else: receipt.answer

    delivery =
      case {request.delivery, request.status} do
        {:acknowledged, _} -> "The worker acknowledged the reply."
        {_, :queued} -> "The next run is queued."
        {:held, _} -> "Waiting for the next run."
        _ -> "Waiting for the worker to acknowledge the reply."
      end

    prefix = "#{request.identifier} · Answer saved via #{channel(receipt.source)}.\n#{delivery}"
    text = prefix <> "\n\n" <> selected
    text = if telegram_text_fits?(text), do: text, else: prefix <> " Open the dashboard for the full reply."
    sent(state, send_text(state, text))
  end

  defp send_owner_request(state, %{answer_allowed: true} = request) do
    nonce = random_id()
    expires = System.system_time(:second) + 900
    title = "#{request.identifier} · Waiting for owner\n\n"

    {text, markup, actions} =
      case request.kind do
        :written ->
          {title <> request.question <> "\n\nReply directly to this message (up to 8,000 UTF-8 bytes).", %{"force_reply" => true}, []}

        :numbered ->
          text = title <> Enum.map_join([request.question | Enum.map(request.options, &"Option #{&1.id}: #{&1.label}\n#{&1.description}")], "\n\n", & &1)
          text = if request.recommended, do: text <> "\n\nRecommended: Option #{request.recommended}.", else: text
          choices = Enum.map(request.options, &%{"text" => "Option #{&1.id}", "callback_data" => "owner_#{&1.id}:#{nonce}"})
          {text, %{"inline_keyboard" => [choices]}, Enum.map(request.options, &"owner_#{&1.id}")}
      end

    if telegram_text_fits?(text) do
      binding =
        request.address
        |> Map.take(["request_id", "attempt_id"])
        |> Map.merge(%{"request_revision" => request.address["revision"], "nonce" => nonce, "expires" => expires})

      case send_text(state, text, %{"reply_markup" => markup}, binding) do
        {:ok, %{"message_id" => id}} ->
          binding = %{owner_issue_id: request.issue_id, owner_kind: request.kind, address: request.address, message_id: id, expires: expires, actions: actions}
          {:ok, %{state | pending: Map.put(state.pending, nonce, binding)}}

        _ ->
          :error
      end
    else
      sent(state, send_text(state, "#{request.identifier} · Open the local dashboard to review and answer the full question."))
    end
  end

  defp send_owner_request(state, _request), do: {:ok, state}

  defp sent(state, {:ok, _}), do: {:ok, state}
  defp sent(_state, _result), do: :error

  defp recent_legacy_results(state) do
    case OperatorDecision.operations(decision_scope_opts(state.scope_id)) do
      {:ok, results} ->
        results
        |> Enum.sort_by(&get_in(&1, [:receipt, :recorded_at]), :desc)
        |> Enum.take(@progress_limit)
        |> Enum.reduce(state, &publish_legacy_result(&2, &1))

      _ ->
        state
    end
  end

  defp publish_legacy_result(state, result) do
    signature = {result.status, result.receipt, result.workpad, result.queue, result.reason}

    if state.legacy_seen[result.operation_id] == signature do
      state
    else
      state = invalidate_buttons(state, &(Map.get(&1, :operation_id) == result.operation_id))

      case send_legacy_result(state, result) do
        {:ok, next} -> %{next | legacy_seen: Map.put(next.legacy_seen, result.operation_id, signature)}
        :error -> state
      end
    end
  end

  defp send_legacy_result(state, result) do
    text = "#{result.identifier} · " <> legacy_result_text(result)

    if result.pending_step do
      nonce = random_id()
      keyboard = %{"inline_keyboard" => [[%{"text" => "Check answer status", "callback_data" => "decision_reconcile:#{nonce}"}]]}

      case send_text(state, text, %{"reply_markup" => keyboard}, %{"request_id" => nonce}) do
        {:ok, %{"message_id" => id}} ->
          binding = %{
            operation_id: result.operation_id,
            message_id: id,
            actions: ["decision_reconcile"],
            expires: System.system_time(:second) + 900
          }

          {:ok, %{state | pending: Map.put(state.pending, nonce, binding)}}

        _ ->
          :error
      end
    else
      sent(state, send_text(state, text))
    end
  end

  defp legacy_result_text(%{receipt: nil, status: :conflict}),
    do: "The original answer could not be verified. Check the current checkpoint in the dashboard."

  defp legacy_result_text(%{receipt: nil}), do: "Answer status unconfirmed. Use Check answer status to look for the original receipt."

  defp legacy_result_text(result) do
    receipt = result.receipt
    answer = option_label(result.options, receipt.answer)

    checkpoint =
      case {result.queue, result.workpad} do
        {:confirmed, _} -> "The Workpad is resolved and Linear confirmed Todo."
        {_, :changed} -> "The Workpad changed. Open the dashboard to check the current checkpoint."
        {:pending, _} -> "The Workpad is resolved. The move to Todo is unconfirmed."
        {:changed, _} -> "Linear changed after the answer was saved."
        {_, :confirmed} -> "The Workpad is resolved. " <> recorded_reason(result.reason)
        _ -> "The Workpad update is pending."
      end

    "#{answer} saved via #{channel(receipt.source)}. #{checkpoint}"
  end

  defp option_label(options, answer) do
    case Enum.find(options, &(&1.id == answer)) do
      %{label: label} -> "Option #{answer}: #{label}"
      _ -> "Option #{answer}"
    end
  end

  defp channel("telegram"), do: "Telegram"
  defp channel("browser"), do: "the browser"

  defp handle_callback(callback, state) do
    credentials = state.credentials

    with %{
           "id" => callback_id,
           "data" => data,
           "from" => %{"id" => user},
           "message" => %{"message_id" => message_id, "chat" => %{"id" => chat, "type" => "private"}}
         } <- callback,
         true <- credentials["chat_id"] == chat and credentials["user_id"] == user and is_binary(data),
         [action, nonce] <- String.split(data, ":", parts: 2),
         %{message_id: ^message_id} = request <- state.pending[nonce],
         true <- action in request.actions,
         true <- request.expires >= System.system_time(:second) do
      perform_callback(action, nonce, request, callback_id, callback, state)
    else
      _ -> reject_callback(callback, state)
    end
  end

  defp perform_callback("option_" <> option_id, _nonce, %{decision: decision} = request, callback_id, _callback, state)
       when is_map(decision) do
    acknowledge_callback(state, callback_id)
    state = invalidate_issue_buttons(state, request.id)
    option = Enum.find(decision.options, &(&1.id == option_id))

    task =
      Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn ->
        with {:ok, item} <- callback_context(request, state.scope_id),
             true <- pending_owner_decision?(item),
             true <- item.decision.digest == decision.digest do
          submit_decision(state, item, option_id)
        else
          _ -> existing_legacy_result(request, state)
        end
      end)

    choice = %{task: task, id: request.id, digest: decision.digest, label: option.label, option_id: option_id, epoch: state.pairing_epoch}
    %{state | decisions: Map.put(state.decisions, task.ref, choice)}
  end

  defp perform_callback("owner_" <> option, _nonce, %{owner_kind: :numbered} = request, callback_id, _callback, state) do
    acknowledge_callback(state, callback_id)
    start_owner_reply(state, request, option)
  end

  defp perform_callback("decision_reconcile", nonce, %{operation_id: id} = request, callback_id, _callback, state) do
    acknowledge_callback(state, callback_id)
    clear_keyboard(state, request.message_id)
    state = %{state | pending: Map.delete(state.pending, nonce), legacy_seen: Map.delete(state.legacy_seen, id)}
    opts = decision_scope_opts(state.scope_id)
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> OperatorDecision.reconcile(id, opts) end)
    %{state | decisions: Map.put(state.decisions, task.ref, %{task: task, kind: :reconciliation, epoch: state.pairing_epoch})}
  end

  defp perform_callback(action, nonce, request, callback_id, callback, state) do
    with {:ok, context} <- callback_context(request, state.scope_id),
         true <- action_available?(action, context) do
      acknowledge_callback(state, callback_id)
      state = %{state | pending: Map.delete(state.pending, nonce)}
      clear_keyboard(state, request.message_id)
      {state, message} = callback_action(action, context, state)
      send_text(state, message)
      state
    else
      _ -> reject_callback(callback, state)
    end
  end

  defp existing_legacy_result(%{operation_id: id}, state) when is_binary(id), do: get_legacy_operation(state, id)
  defp existing_legacy_result(_request, _state), do: {:error, :changed_checkpoint}

  defp submit_decision(%{decide: decide}, item, option) when is_function(decide, 2), do: decide.(item, option)
  defp submit_decision(state, item, option), do: OperatorDecision.submit(item, option, :telegram, decision_scope_opts(state.scope_id))

  defp decision_scope_opts(scope), do: [expected_scope: control_scope(scope)]
  defp control_scope(:memory), do: nil
  defp control_scope(scope), do: scope

  defp action_available?(action, item) when action in ["resume", "confirm"], do: not pending_owner_decision?(item)
  defp action_available?("verify", _item), do: OperatorVerification.available?()
  defp action_available?(_action, _context), do: true

  defp acknowledge_callback(state, callback_id) do
    scoped_request(state, state.credentials["token"], "answerCallbackQuery", %{
      "callback_query_id" => callback_id,
      "text" => "Checking this checkpoint…"
    })
  end

  defp start_owner_reply(state, request, answer) do
    reply = state.reply_owner
    params = owner_reply_params(state, request.address, answer)
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> reply.(params) end)
    choice = %{task: task, kind: :owner_reply, epoch: state.pairing_epoch}
    %{state | decisions: Map.put(state.decisions, task.ref, choice)}
  end

  defp owner_reply_params(state, address, answer),
    do: %{"address" => address, "answer" => answer, "source" => "telegram", "expected_scope" => state.scope_id}

  defp finish_decision(reference, result, state) do
    {choice, decisions} = Map.pop(state.decisions, reference)
    state = %{state | decisions: decisions}

    if choice.epoch == state.pairing_epoch and active_scope?(state) do
      {:noreply, decision_reply(choice, result, state)}
    else
      {:noreply, state}
    end
  end

  defp decision_reply(%{kind: :owner_reply}, {:ok, _}, state), do: refresh_owner_requests(state)

  defp decision_reply(%{kind: :owner_reply}, {:error, :operator_call_unconfirmed}, state),
    do: reply(state, "The reply status is unconfirmed. Send /status to check for the saved answer.")

  defp decision_reply(%{kind: :owner_reply}, _result, state),
    do: reply(state, "The reply could not be saved. Check the current question or use /status.")

  defp decision_reply(_choice, {:ok, %{operation_id: id}}, state), do: refresh_legacy_operation(state, id)

  defp decision_reply(%{kind: :reconciliation}, _result, state),
    do: reply(state, "The answer status is unconfirmed. Use /status or check the same operation in the dashboard.")

  defp decision_reply(choice, result, state) do
    selected = "Option #{choice.option_id}: #{choice.label}"
    {message, recorded?} = decision_result_message(selected, result)
    send_text(state, message)
    answered = if recorded?, do: Map.put(state.answered, choice.id, choice.digest), else: state.answered
    %{state | answered: answered}
  end

  defp decision_result_message(selected, {:ok, :queued}),
    do: {"Selected #{selected}. Your answer was recorded and the issue returned to Todo. Intake controls when work starts.", true}

  defp decision_result_message(selected, {:ok, :recorded, :queue_update_unconfirmed}),
    do: {"Selected #{selected}. Your answer was recorded. I could not confirm whether the issue moved to Todo. Send /status to check Linear's current state.", true}

  defp decision_result_message(selected, {:ok, :recorded, reason}),
    do: {"Selected #{selected}. Your answer was recorded. This action did not queue the issue. #{recorded_reason(reason)} Send /status for the current checkpoint.", true}

  defp decision_result_message(_selected, {:error, reason}) when reason in [:already_answered, :decision_already_answered],
    do: {"This question already has a recorded answer. No replacement was saved. Send /status for the current checkpoint.", true}

  defp decision_result_message(_selected, _result),
    do: {"The answer could not be confirmed. No new answer is assumed. Send /status for fresh options and the current checkpoint.", false}

  defp recorded_reason(reason) when reason in [:dependencies_pending, :dependency_unresolved], do: "Other issues still need to finish."
  defp recorded_reason(reason) when reason in [:issue_held, :issue_held_or_active], do: "The issue is held or already running."
  defp recorded_reason(:host_verification_required), do: "The browser tests on this Mac still need to pass."
  defp recorded_reason(:operator_state_unavailable), do: "The factory controls need attention before work can resume."

  defp recorded_reason(reason) when reason in [:workpad_changed, :checkpoint_changed, :workpad_update_unconfirmed, :answer_labels_unconfirmed],
    do: "The saved checkpoint needs to be reconciled with your recorded answer."

  defp recorded_reason(_reason), do: "Another queue or health condition still needs to be resolved."

  defp callback_context(%{intake_paused: expected}, scope) do
    case Orchestrator.scoped_snapshot(Orchestrator, 5_000, scope) do
      %{operator: %{paused: ^expected, error: nil}} -> {:ok, :intake}
      _ -> :error
    end
  end

  defp callback_context(%{test_question: true}, _scope), do: {:ok, :test_question}

  defp callback_context(request, scope) do
    with %{error: nil, issues: issues} <- OperatorBoard.snapshot_for(scope),
         item when not is_nil(item) <- Enum.find(issues, &(&1.id == request.id)),
         true <- same_checkpoint?(item, request) do
      {:ok, item}
    else
      _ -> :error
    end
  end

  defp same_checkpoint?(item, request) do
    needs_attention?(item) and item.revision == request.revision and same_workpad?(item, request) and
      same_decision?(Map.get(item, :decision), Map.get(request, :decision))
  end

  defp same_workpad?(item, request) do
    {item.workpad_updated_at, Map.get(item, :workpad_id), workpad_digest(item)} ==
      {request.workpad_updated_at, request.workpad_id, request.workpad_digest}
  end

  defp same_decision?(%{digest: digest}, %{digest: digest}), do: true
  defp same_decision?(_item, nil), do: true
  defp same_decision?(_item, _request), do: false

  defp checkpoint_request(item, message_id, actions, expires_in) do
    %{
      id: item.id,
      revision: item.revision,
      workpad_updated_at: item.workpad_updated_at,
      workpad_id: Map.get(item, :workpad_id),
      workpad_digest: workpad_digest(item),
      expires: System.system_time(:second) + expires_in,
      message_id: message_id,
      actions: actions
    }
  end

  defp invalidate_issue_buttons(state, id) do
    invalidate_buttons(state, &(Map.get(&1, :id) == id))
  end

  defp invalidate_buttons(state, matches?) do
    {old, pending} = Enum.split_with(state.pending, fn {_nonce, request} -> matches?.(request) end)
    Enum.each(old, fn {_nonce, request} -> clear_keyboard(state, request.message_id) end)
    %{state | pending: Map.new(pending)}
  end

  defp clear_keyboard(state, message_id) do
    scoped_request(state, state.credentials["token"], "editMessageReplyMarkup", %{
      "chat_id" => state.credentials["chat_id"],
      "message_id" => message_id,
      "reply_markup" => %{"inline_keyboard" => []}
    })
  end

  defp callback_action("pause", _item, state) do
    case operate(state, :pause, %{}) do
      {:ok, _} -> {state, "Intake paused. Current runs continue."}
      {:error, :operator_call_unconfirmed} -> {state, intake_unconfirmed()}
      _ -> {state, "Pause could not be saved. Inspect the local dashboard."}
    end
  end

  defp callback_action("test_accept", :test_question, state),
    do: {test_status(state, "accepted"), "Test accepted. Linear issues, intake, and project work were not changed."}

  defp callback_action("test_decline", :test_question, state),
    do: {test_status(state, "declined"), "Test declined. Linear issues, intake, and project work were not changed."}

  defp callback_action("intake_review", :intake, state) do
    message = "Turn intake on? Symphony can start eligible Todo issues and retries as soon as you confirm."
    state = offer_intake_action(state, true, "intake_confirm", "Confirm resume intake", message)
    {state, "Intake stays paused until you confirm."}
  end

  defp callback_action("intake_confirm", :intake, state) do
    case operate(state, :resume_intake, %{}) do
      {:ok, _} -> {state, "Intake is on. Eligible Todo issues can start."}
      {:error, :operator_call_unconfirmed} -> {state, intake_unconfirmed()}
      _ -> {state, "Intake could not resume. Check the dashboard for a running test or a stale Linear board."}
    end
  end

  defp callback_action("verify", item, state) do
    with {:ok, _} <- operate(state, :pause, %{}),
         :ok <- operate(state, :verify, %{"issue_id" => item.id, "revision" => item.revision}) do
      {state, "The Mac started the browser tests for #{item.identifier}. Intake is paused. I'll send the result here."}
    else
      {:error, :operator_call_unconfirmed} ->
        {state, "The request status is unconfirmed. Check intake and the browser-check status in the dashboard."}

      _ ->
        {state, "The tests could not start. Wait for active runs to finish and check the dashboard."}
    end
  end

  defp callback_action("resume", item, state) do
    nonce = random_id()

    request = checkpoint_request(item, nil, ["confirm"], 300)

    result =
      send_text(
        state,
        "Return #{item.identifier} to Todo? Confirm only after resolving the blocker. Intake must be paused and no agents can be running.",
        %{
          "reply_markup" => %{
            "inline_keyboard" => [
              [%{"text" => "Return to Todo", "callback_data" => "confirm:" <> nonce}]
            ]
          }
        },
        %{"request_id" => nonce}
      )

    case result do
      {:ok, %{"message_id" => id}} ->
        {%{state | pending: Map.put(state.pending, nonce, %{request | message_id: id})}, "Waiting for your explicit confirmation."}

      _ ->
        {state, "Confirmation could not be sent. Use the local dashboard."}
    end
  end

  defp callback_action("confirm", item, state) do
    result =
      resume_work(
        state,
        item,
        "The paired operator confirmed from Telegram that this exact saved blocker was resolved. Recheck the current source and all remaining gates; this does not grant new tool permissions or waive a failed check."
      )

    message =
      case result do
        :ok ->
          "#{item.identifier} returned to Todo. Intake is paused. Send /intake when you're ready to start queued work."

        {:error, reason} when reason in [:resume_unconfirmed, :operator_call_unconfirmed] ->
          "The move to Todo is unconfirmed. Send /status to check the saved checkpoint."

        _ ->
          "Resume was refused because the checkpoint, scope, or workspace changed. Use /status and inspect the current evidence."
      end

    {state, message}
  end

  defp callback_action(_action, _item, state), do: {state, "Unsupported action. Use /status."}

  defp operate(%{operate: operation}, action, target) when is_function(operation, 2), do: operation.(action, target)
  defp operate(state, action, target), do: OperatorOperations.paired(action, target, control_scope(state.scope_id))

  defp resume_work(%{resume: resume}, item, note) when is_function(resume, 2), do: resume.(item, note)

  defp resume_work(state, item, note),
    do: OperatorBoard.resume_target(item.id, item.revision, note, {:interactive, control_scope(state.scope_id)})

  defp intake_unconfirmed, do: "The intake change is unconfirmed. Send /intake to check its current setting."

  defp send_text(state, text, extra \\ %{}, binding \\ %{}) do
    scoped_request(
      state,
      state.credentials["token"],
      "sendMessage",
      Map.merge(%{"chat_id" => state.credentials["chat_id"], "text" => text, "link_preview_options" => %{"is_disabled" => true}}, extra),
      binding
    )
  end

  @spec verification_finished(String.t(), term()) :: :ok
  def verification_finished(identifier, result) do
    verification_finished(OperatorScope.observation_id(), identifier, result)
  end

  @spec verification_finished(scope_id(), String.t(), term()) :: :ok
  def verification_finished(scope, identifier, result) do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, {:verification, scope, identifier, result})
    :ok
  end

  defp reject_callback(callback, state) do
    if get_in(callback, ["from", "id"]) == state.credentials["user_id"] and
         get_in(callback, ["message", "chat", "id"]) == state.credentials["chat_id"] and is_binary(callback["id"]) do
      scoped_request(state, state.credentials["token"], "answerCallbackQuery", %{
        "callback_query_id" => callback["id"],
        "text" => "Expired or changed checkpoint. Send /status for fresh buttons."
      })
    end

    state
  end

  defp factory_name do
    case Project.current() do
      %{"name" => name} -> name
      nil -> "Software Factory"
    end
  end

  defp example_issue, do: if(Project.current(), do: "TEAM-123", else: "DEMO-179")

  defp default_path do
    if ManagedProject.managed?(), do: ManagedProject.telegram_file() || "", else: standalone_path()
  end

  defp standalone_path do
    if Project.current() || match?({:ok, _}, fixture_endpoint()) do
      Path.join([Config.local_workspace_root(), ".symphony", "telegram.json"])
    else
      Path.join([System.user_home!(), ".config", "software-factory", Path.basename(Config.local_workspace_root()), "telegram.json"])
    end
  end

  defp read_credentials(path) do
    managed? = ManagedProject.managed?()

    with {:ok, %{type: :regular, mode: mode}} <- File.lstat(path),
         0 <- Bitwise.band(mode, 0o077),
         {:ok, content} <- File.read(path),
         {:ok, credentials} <- Jason.decode(content) do
      case credentials do
        %{"shared_receiver" => _, "shared_bot_token" => token, "username" => _} when is_binary(token) ->
          credentials |> Map.drop(["shared_bot_token", "pair_code", "pair_expires"]) |> Map.put("token", token)

        %{"token" => token, "username" => _} when is_binary(token) and not managed? ->
          credentials

        _ ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp save_credentials(state, credentials) do
    if active_scope?(state), do: OperatorState.save(state.path, credentials), else: {:error, :scope_unavailable}
  end

  defp scoped_state(state) do
    if active_scope?(state), do: {true, state}, else: {false, reset_conversation(state)}
  end

  defp active_scope?(state), do: state.scope_id != nil and state.scope_id == OperatorScope.observation_id()

  defp reset_conversation(state) do
    %{state | items: [], pending: %{}, seen: %{}, answered: %{}, owner_seen: %{}, legacy_seen: %{}, legacy_watched: MapSet.new(), pairing_epoch: make_ref(), last_test: nil}
  end

  defp scoped_request(state, token, method, params, binding \\ %{}) do
    if active_scope?(state),
      do: transport_request(state, token, method, params, binding),
      else: {:error, :scope_unavailable}
  end

  defp transport_request(%{credentials: %{"shared_receiver" => path}, path: source}, token, "getUpdates", params, _binding) do
    # Keep managed acknowledgements separate from the legacy, unscoped offset.
    query =
      if ManagedProject.managed?() do
        %{"project" => Config.launched_project_id(), "project_offset" => params["offset"]}
      else
        %{"offset" => params["offset"]}
      end

    with {:ok, %{"updates" => updates} = response} when is_list(updates) <- shared_request(path, source, token, query),
         true <- Map.fetch(response, "project") == Map.fetch(query, "project") do
      {:ok, updates}
    else
      _ -> {:error, :shared_receiver_unavailable}
    end
  end

  defp transport_request(%{credentials: %{"shared_receiver" => path}} = state, token, "sendMessage", %{"reply_markup" => _} = params, binding) do
    if ManagedProject.managed?() do
      send_scoped_message(state, path, token, scoped_buttons(params), binding)
    else
      state.request.(token, "sendMessage", params)
    end
  end

  defp transport_request(state, token, method, params, _binding), do: state.request.(token, method, params)

  defp send_scoped_message(state, path, token, params, binding) do
    with {:ok, %{"message_id" => message_id}} = result <- state.request.(token, "sendMessage", params) do
      binding = Map.merge(binding, %{"action" => "bind", "project" => Config.launched_project_id(), "message_id" => message_id})

      case shared_request(path, state.path, token, binding) do
        {:ok, %{"ok" => true}} ->
          result

        _ ->
          Logger.warning("The shared Telegram receiver could not confirm an outgoing message binding")
          {:error, :shared_receiver_unavailable}
      end
    end
  end

  defp scoped_buttons(%{"reply_markup" => %{"inline_keyboard" => keyboard} = markup} = params) do
    buttons = Enum.map(keyboard, fn row -> Enum.map(row, &scope_button/1) end)
    Map.put(params, "reply_markup", %{markup | "inline_keyboard" => buttons})
  end

  defp scoped_buttons(params), do: params

  defp scope_button(button), do: Map.replace_lazy(button, "callback_data", &("sm:" <> &1))

  # The host receiver owns incoming updates and their project-scoped acks.
  # Bot credentials stay out of this local request.
  defp shared_request(path, source, token, fields) when is_binary(path) do
    [bot_id | _] = String.split(token, ":", parts: 2)
    options = [:binary, active: false, packet: :line, packet_size: 4_194_304]

    with :absolute <- Path.type(path),
         {:ok, socket} <- :gen_tcp.connect({:local, String.to_charlist(path)}, 0, options, 2_000) do
      try do
        query = Map.merge(fields, %{"source" => source, "bot_id" => bot_id})

        with :ok <- :gen_tcp.send(socket, [Jason.encode!(query), "\n"]),
             {:ok, response} <- :gen_tcp.recv(socket, 0, 5_000),
             {:ok, decoded} <- Jason.decode(response) do
          {:ok, decoded}
        else
          _ -> {:error, :shared_receiver_unavailable}
        end
      after
        :gen_tcp.close(socket)
      end
    else
      _ -> {:error, :shared_receiver_unavailable}
    end
  end

  defp shared_request(_path, _source, _token, _fields), do: {:error, :shared_receiver_unavailable}

  defp random_id, do: :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)

  @spec request(String.t(), String.t(), map()) :: {:ok, term()} | {:error, atom()}
  def request(token, method, params) do
    with {:ok, endpoint} <- telegram_endpoint(token),
         {:ok, %{status: 200, body: %{"ok" => true, "result" => result}}} <-
           Req.post("#{endpoint}/bot#{token}/#{method}", json: params, retry: false, redirect: false, receive_timeout: 25_000) do
      {:ok, result}
    else
      {:ok, %{status: status, body: %{"ok" => false}}} when status in 400..499 -> {:error, :telegram_rejected}
      _ -> {:error, :telegram_request_failed}
    end
  end

  defp telegram_endpoint(token) do
    case fixture_endpoint() do
      nil ->
        {:ok, "https://api.telegram.org"}

      {:ok, endpoint} ->
        if Regex.match?(~r/\A\d+:symphony-fixture-[A-Za-z0-9_-]{8,160}\z/, token), do: {:ok, endpoint}, else: :error

      :error ->
        :error
    end
  end

  defp fixture_endpoint do
    case System.get_env("SYMPHONY_TEST_TELEGRAM_ENDPOINT") do
      nil ->
        nil

      endpoint ->
        with {:ok, %URI{path: path}} when path in [nil, "", "/"] <- loopback_uri(endpoint),
             {:ok, config} <- Config.settings(),
             {:ok, _} <- loopback_uri(config.tracker.endpoint),
             expected when is_binary(expected) <- System.get_env("SYMPHONY_TEST_TELEGRAM_STATE_ROOT"),
             {:ok, ^expected} <- PathSafety.canonicalize(Config.local_workspace_root()),
             {:ok, %{type: :directory, mode: mode}} <- File.lstat(expected),
             0 <- Bitwise.band(mode, 0o077) do
          {:ok, String.trim_trailing(endpoint, "/")}
        else
          _ -> :error
        end
    end
  end

  defp loopback_uri(value) do
    case URI.new(value) do
      {:ok, %URI{scheme: "http", host: host, port: port, userinfo: nil, query: nil, fragment: nil} = uri}
      when host in ["127.0.0.1", "::1"] and port in 1..65_535 ->
        {:ok, uri}

      _ ->
        :error
    end
  end
end
