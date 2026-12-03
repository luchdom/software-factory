defmodule SymphonyElixir.OperatorOperations do
  @moduledoc """
  Runs guarded operator actions and retains redacted receipts for local API calls.
  """

  use GenServer
  require Logger

  alias SymphonyElixir.{ExternalProjectControl, HttpServer, OperatorBoard, OperatorDecision}
  alias SymphonyElixir.{OperatorScope, OperatorState, Orchestrator, PathSafety}
  alias SymphonyElixirWeb.{Endpoint, ObservabilityPubSub}

  @retention 200
  @journal_size 512_000
  @build_environment Application.compile_env(:symphony_elixir, :build_environment, :local)
  @actions %{
    "pause" => :pause,
    "resume_intake" => :resume_intake,
    "stop_attempt" => :stop_attempt,
    "requeue_hold" => :requeue_hold,
    "verify" => :verify,
    "return_to_todo" => :return_to_todo,
    "reconcile_owner_receipt" => :reconcile_owner_receipt
  }

  @spec start_link(keyword()) :: GenServer.on_start() | :ignore
  def start_link(_opts) do
    if HttpServer.operator_api_enabled?() and HttpServer.operator_enabled?() do
      GenServer.start_link(__MODULE__, [], name: __MODULE__)
    else
      :ignore
    end
  end

  @spec actions() :: [String.t()]
  def actions, do: Map.keys(@actions)

  @spec browser(atom(), map(), GenServer.server()) :: :ok | {:ok, map()} | {:error, term()}
  def browser(action, target, orchestrator), do: browser(action, target, orchestrator, active_scope_id())

  @spec browser(atom(), map(), GenServer.server(), String.t() | nil) :: :ok | {:ok, map()} | {:error, term()}
  def browser(action, target, orchestrator, expected_scope) do
    cond do
      Endpoint.config(:operator_controls_enabled) != true -> {:error, :controls_disabled}
      active_scope_id() != expected_scope -> {:error, :scope_unavailable}
      true -> interactive(:browser, action, target, orchestrator, expected_scope)
    end
  end

  @spec paired(atom(), map()) :: :ok | {:ok, map()} | {:error, term()}
  def paired(action, target), do: paired(action, target, active_scope_id())

  @spec paired(atom(), map(), String.t() | nil) :: :ok | {:ok, map()} | {:error, term()}
  def paired(action, target, expected_scope) do
    cond do
      not HttpServer.operator_enabled?() -> {:error, :controls_disabled}
      active_scope_id() != expected_scope -> {:error, :scope_unavailable}
      true -> interactive(:telegram, action, target, Orchestrator, expected_scope)
    end
  end

  @doc false
  @spec verification_finished(:browser | :telegram, String.t(), term()) :: :ok
  def verification_finished(source, issue_id, result) do
    {status, code} = outcome(:verify, result)
    id = if safe_id?(issue_id), do: issue_id

    log(%{
      "source" => source,
      "profile_id" => current_profile_id(),
      "action" => "verify",
      "target" => %{"issue_id" => id},
      "status" => status,
      "code" => code
    })
  end

  @spec submit(map(), GenServer.server()) :: {:ok, map()} | {:error, atom()}
  def submit(request, orchestrator) do
    if SymphonyElixir.Config.external_observer?(),
      do: {:error, :externally_managed},
      else: call({:submit, request, orchestrator})
  end

  @spec get(String.t(), GenServer.server()) :: {:ok, map()} | {:error, atom()}
  def get(id, orchestrator), do: call({:get, id, orchestrator})

  @spec scope() :: {:ok, OperatorScope.t()} | {:error, atom()}
  def scope, do: call(:scope)

  defp call({:submit, _, _} = message), do: call(message, :infinity, :operator_call_unconfirmed)
  defp call(message), do: call(message, 5_000, :unavailable)

  defp call(message, timeout, exit_code) do
    GenServer.call(__MODULE__, message, timeout)
  catch
    :exit, {:noproc, _} -> {:error, :unavailable}
    :exit, _ -> {:error, exit_code}
  end

  @impl true
  def init([]) do
    with {:ok, scope} <- OperatorScope.current(),
         :ok <- HttpServer.pin_operator_scope(scope.id) do
      path = Path.join([scope.root, ".symphony", "operator-operations-#{scope.id}.json"])
      receipts = restore(path, scope)

      Enum.each(receipts || %{}, &log_interrupted/1)

      {:ok, %{scope: scope, path: path, receipts: receipts, tasks: %{}}}
    else
      _error ->
        HttpServer.pin_operator_scope(:unavailable)
        {:ok, %{scope: nil}}
    end
  end

  defp log_interrupted({_id, %{"code" => "interrupted"} = receipt}),
    do: log(Map.put(receipt, "finished_at", now()))

  defp log_interrupted(_receipt), do: :ok

  @impl true
  def handle_call(:scope, _from, state), do: {:reply, checked_scope(state), state}

  def handle_call({:get, id, orchestrator}, _from, state) do
    result =
      with true <- safe_id?(id),
           {:ok, scope} <- checked_scope(state) do
        case Map.fetch(state.receipts, id) do
          {:ok, receipt} -> {:ok, public_receipt(receipt)}
          :error -> owner_receipt(id, orchestrator, scope.id)
        end
      else
        false -> {:error, :invalid_request}
        error -> error
      end

    {:reply, result, state}
  end

  def handle_call({:submit, request, orchestrator}, _from, state) do
    with {:ok, scope} <- checked_scope(state),
         {:ok, id, action, target} <- parse(request, scope) do
      fingerprint = OperatorScope.digest({action, target})

      case state.receipts[id] do
        nil ->
          start_operation(id, action, target, scope, fingerprint, orchestrator, state)

        %{"fingerprint" => ^fingerprint, "status" => "uncertain"} = previous when action == :reconcile_owner_receipt ->
          retry_operation(previous, action, target, scope, orchestrator, state)

        %{"fingerprint" => ^fingerprint} = previous ->
          {:reply, {:ok, public_receipt(previous)}, state}

        previous ->
          log(finish(previous, "rejected", "operation_conflict"))
          {:reply, {:error, :operation_conflict}, state}
      end
    else
      {:error, code} = error ->
        Logger.info("operator_operation source=api status=rejected code=#{code}")
        {:reply, error, state}
    end
  end

  @impl true
  def handle_info({ref, {status, code, target}}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    complete(ref, status, code, target, state)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) when is_map_key(state.tasks, ref),
    do: complete(ref, "uncertain", "interrupted", %{}, state)

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def format_status(status), do: status |> Map.replace(:state, :redacted) |> Map.replace(:message, :redacted)

  defp checked_scope(%{scope: %{id: id} = scope, receipts: receipts}) when is_map(receipts) do
    case OperatorScope.current() do
      {:ok, %{id: ^id}} -> {:ok, scope}
      _ -> {:error, :scope_unavailable}
    end
  end

  defp checked_scope(%{scope: nil}), do: {:error, :scope_unavailable}
  defp checked_scope(_state), do: {:error, :unavailable}

  defp start_operation(id, action, target, scope, fingerprint, orchestrator, state) do
    receipt = %{
      "operation_id" => id,
      "profile_id" => current_profile_id(),
      "scope" => scope.id,
      "source" => "api",
      "action" => Atom.to_string(action),
      "target" => Map.take(target, ["issue_id", "attempt_id", "hold_id", "original_operation_id"]),
      "fingerprint" => fingerprint,
      "started_at" => now(),
      "status" => "pending",
      "code" => "accepted"
    }

    case retain(state.receipts, receipt) do
      {:ok, receipts} -> enqueue(receipt, receipts, action, target, scope, orchestrator, state)
      {:error, _} -> {:reply, {:error, :unavailable}, state}
    end
  end

  defp retry_operation(previous, action, target, scope, orchestrator, state) do
    receipt = previous |> Map.merge(%{"status" => "pending", "code" => "reconciling"}) |> Map.delete("finished_at")
    receipts = Map.put(state.receipts, receipt["operation_id"], receipt)
    enqueue(receipt, receipts, action, target, scope, orchestrator, state)
  end

  defp enqueue(receipt, receipts, action, target, scope, orchestrator, state) do
    case save(state.path, receipts) do
      :ok ->
        task =
          Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn ->
            guarded_outcome(scope, action, target, orchestrator)
          end)

        log(receipt)
        {:reply, {:ok, public_receipt(receipt)}, %{state | receipts: receipts, tasks: Map.put(state.tasks, task.ref, receipt["operation_id"])}}

      {:error, _} ->
        log(finish(receipt, "rejected", "unavailable"))
        {:reply, {:error, :unavailable}, state}
    end
  end

  defp guarded_outcome(scope, action, target, orchestrator) do
    result =
      case scope_matches(scope.id) do
        {:ok, _current} -> admitted_dispatch(action, target, orchestrator, :await, scope.id)
        error -> error
      end

    {status, code} = outcome(action, result)
    {status, code, completed_target(action, result)}
  catch
    _, _ -> {"uncertain", "interrupted", %{}}
  end

  defp complete(ref, status, code, target, state) do
    {id, tasks} = Map.pop!(state.tasks, ref)
    receipt = state.receipts[id] |> update_in(["target"], &Map.merge(&1, target)) |> finish(status, code)
    receipts = Map.put(state.receipts, id, receipt)

    receipts =
      case save(state.path, receipts) do
        :ok ->
          log(receipt)
          receipts

        {:error, _} ->
          uncertain = finish(receipt, "uncertain", "receipt_write_failed")
          log(uncertain)
          Map.put(receipts, id, uncertain)
      end

    ObservabilityPubSub.broadcast_update()
    {:noreply, %{state | receipts: receipts, tasks: tasks}}
  end

  defp parse(%{"operation_id" => id, "action" => name, "scope" => id_from_request, "target" => params} = request, scope)
       when map_size(request) == 4 and is_map(params) do
    with true <- safe_id?(id),
         action when is_atom(action) and not is_nil(action) <- @actions[name],
         {:ok, target} <- normalize(action, params) do
      if id_from_request == scope.id, do: {:ok, id, action, target}, else: {:error, :wrong_scope}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp parse(_request, _scope), do: {:error, :invalid_request}

  defp normalize(action, params) when action in [:pause, :resume_intake] and map_size(params) == 0, do: {:ok, params}

  defp normalize(:stop_attempt, %{"issue_id" => id, "attempt_id" => attempt} = params) when map_size(params) == 2,
    do: checked_target(params, [id, attempt])

  defp normalize(:verify, %{"issue_id" => id, "revision" => revision} = params) when map_size(params) == 2,
    do: checked_target(params, [id, revision])

  defp normalize(:requeue_hold, %{"issue_id" => id, "revision" => revision, "hold_id" => hold} = params) do
    note = Map.get(params, "note", "")

    if map_size(Map.drop(params, ["note"])) == 3 and valid_note?(note) do
      checked_target(Map.put(params, "note", note), [id, revision, hold])
    end
  end

  defp normalize(:return_to_todo, %{"issue_id" => id, "revision" => revision, "note" => note} = params) when map_size(params) == 3 do
    if valid_note?(note) and String.trim(note) != "", do: checked_target(params, [id, revision])
  end

  defp normalize(:reconcile_owner_receipt, %{"original_operation_id" => original} = params) when map_size(params) == 1,
    do: checked_target(params, [original])

  defp normalize(_action, _params), do: nil

  defp checked_target(params, ids) do
    if Enum.all?(ids, &safe_id?/1), do: {:ok, params}
  end

  defp valid_note?(note), do: is_binary(note) and byte_size(note) <= 8_000

  defp safe_id?(id), do: OperatorScope.public_id?(id) and is_nil(HttpServer.operator_api_role(id))

  defp interactive(source, action, target, orchestrator, expected_scope) do
    visible = for {key, id} <- Map.take(target, ["issue_id", "attempt_id", "hold_id"]), safe_id?(id), into: %{}, do: {key, id}

    receipt = %{
      "source" => source,
      "profile_id" => current_profile_id(),
      "action" => action,
      "target" => visible,
      "status" => "pending",
      "code" => "accepted"
    }

    log(receipt)
    result = admitted_dispatch(action, target, orchestrator, {:background, source}, expected_scope)

    unless action == :verify and result == :ok do
      {status, code} = outcome(action, result)
      log(finish(receipt, status, code))
    end

    result
  end

  defp current_profile_id do
    with {:ok, scope} <- OperatorScope.current(),
         true <- safe_id?(scope.profile_id) do
      scope.profile_id
    else
      _ -> nil
    end
  end

  defp active_scope_id do
    case OperatorScope.current() do
      {:ok, %{id: id}} -> id
      _ -> nil
    end
  end

  defp scope_matches(id) do
    case OperatorScope.current() do
      {:ok, %{id: ^id}} = result -> result
      _ -> {:error, :scope_unavailable}
    end
  end

  defp scoped_params(params, nil), do: params
  defp scoped_params(params, scope), do: Map.put(params, "expected_scope", scope)

  defp admitted_dispatch(:move_to_todo, %{"issue_id" => id, "revision" => revision} = target, orchestrator, {:background, :browser}, scope)
       when is_binary(scope) and is_binary(revision) do
    result =
      with %{error: nil, updated_at: time, issues: issues} when is_binary(time) <- OperatorBoard.snapshot_for(scope),
           %{revision: ^revision} = item <- Enum.find(issues, &(&1.id == id)) do
        if SymphonyElixir.Config.external_observer?() do
          ExternalProjectControl.move_to_todo(scope, target["control_revision"], item)
        else
          GenServer.call(orchestrator, {:board_move_to_todo, scope, item}, :infinity)
        end
      else
        _ -> {:error, :stale_target}
      end

    OperatorBoard.refresh()
    result
  catch
    :exit, _ ->
      OperatorBoard.refresh()
      {:error, :board_move_unconfirmed}
  end

  defp admitted_dispatch(action, target, orchestrator, mode, scope) do
    if SymphonyElixir.Config.external_observer?(),
      do: {:error, :externally_managed},
      else: dispatch(action, target, orchestrator, mode, scope)
  end

  defp dispatch(:pause, %{}, orchestrator, _mode, scope),
    do: Orchestrator.operator_control(orchestrator, :pause, scoped_params(%{}, scope))

  defp dispatch(:resume_intake, %{}, orchestrator, _mode, nil), do: OperatorBoard.continue_intake(orchestrator)

  defp dispatch(:resume_intake, %{}, orchestrator, _mode, scope),
    do: OperatorBoard.scoped_continue_intake(orchestrator, scope)

  defp dispatch(:stop_attempt, %{"issue_id" => id, "attempt_id" => attempt}, orchestrator, _mode, scope),
    do: Orchestrator.operator_control(orchestrator, :stop, scoped_params(%{"id" => id, "attempt_id" => attempt}, scope))

  defp dispatch(:save_instruction, %{"issue_id" => id, "text" => text}, orchestrator, _mode, scope) do
    case OperatorBoard.snapshot_for(scope || :memory) do
      %{error: nil, issues: issues} ->
        if Enum.any?(issues, &(&1.id == id)) do
          params = scoped_params(%{"id" => id, "text" => text}, scope)
          Orchestrator.operator_control(orchestrator, :instruction, params)
        else
          {:error, :not_found}
        end

      _ ->
        {:error, :operator_board_unavailable}
    end
  end

  defp dispatch(:verify, %{"issue_id" => id, "revision" => revision}, _orchestrator, mode, scope),
    do: OperatorBoard.verify_checkpoint(id, revision, mode, scope)

  defp dispatch(:requeue_hold, %{"issue_id" => id, "revision" => revision, "hold_id" => hold} = target, _orchestrator, _mode, scope),
    do: OperatorBoard.requeue_review(%{id: id, revision: revision, expected_scope: scope}, hold, Map.get(target, "note", ""))

  defp dispatch(:return_to_todo, %{"issue_id" => id, "revision" => revision, "note" => note}, _orchestrator, mode, scope),
    do: OperatorBoard.resume_target(id, revision, note, {if(mode == :await, do: :api, else: :interactive), scope})

  defp dispatch(:reconcile_owner_receipt, %{"original_operation_id" => original}, orchestrator, :await, scope),
    do: OperatorDecision.reconcile(original, orchestrator: orchestrator, expected_scope: scope)

  defp dispatch(_action, _target, _orchestrator, _mode, _scope), do: {:error, :invalid_request}

  defp outcome(:verify, {:ok, %{"status" => "passed"}}), do: {"applied", "verification_passed"}
  defp outcome(:verify, {:ok, %{"status" => "failed", "exit_code" => 124}}), do: {"rejected", "verification_timed_out"}
  defp outcome(:verify, {:ok, %{"status" => "failed"}}), do: {"rejected", "verification_failed"}
  defp outcome(:verify, {:ok, %{"status" => "stale"}}), do: {"rejected", "verification_stale"}

  defp outcome(:reconcile_owner_receipt, {:ok, %{status: :conflict}}), do: {"rejected", "owner_receipt_conflict"}

  defp outcome(:reconcile_owner_receipt, {:ok, %{status: status, pending_step: step}})
       when status == :unconfirmed or not is_nil(step),
       do: {"uncertain", "owner_receipt_unconfirmed"}

  defp outcome(:reconcile_owner_receipt, {:ok, %{status: :queued}}), do: {"applied", "owner_receipt_queued"}
  defp outcome(:reconcile_owner_receipt, {:ok, _view}), do: {"applied", "owner_receipt_reconciled"}

  defp outcome(_action, {:error, code})
       when code in [
              :operator_call_unconfirmed,
              :resume_unconfirmed,
              :board_move_unconfirmed,
              :verification_crashed,
              :verification_interrupted,
              :verification_receipt_write_failed
            ],
       do: {"uncertain", Atom.to_string(code)}

  defp outcome(_action, {:error, code})
       when code in [
              :issue_not_running,
              :stale_run,
              :stale_review,
              :review_hold_changed,
              :stale_target,
              :resume_rejected_refresh_and_check_scope
            ],
       do: {"rejected", "stale_target"}

  defp outcome(_action, {:error, code})
       when code in [:not_found, :operation_not_found, :journal_not_found, :decision_operation_not_found],
       do: {"rejected", "not_found"}

  defp outcome(_action, {:error, code})
       when code in [
              :pause_intake_and_stop_active_runs_first,
              :verification_busy_or_board_unavailable,
              :host_verification_unconfigured,
              :host_verification_required,
              :verification_workspace_or_origin_invalid,
              :dependencies_unresolved,
              :scope_unavailable,
              :legacy_hold_requires_review,
              :invalid_request,
              :owner_request_open
            ],
       do: {"rejected", Atom.to_string(code)}

  defp outcome(_action, {:error, _reason}), do: {"rejected", "unavailable"}
  defp outcome(_action, :ok), do: {"applied", "confirmed"}
  defp outcome(_action, {:ok, _value}), do: {"applied", "confirmed"}

  defp completed_target(:reconcile_owner_receipt, {:ok, view}) do
    for key <- [:issue_id, :request_id], id = view[key], safe_id?(id), into: %{}, do: {Atom.to_string(key), id}
  end

  defp completed_target(_action, _result), do: %{}

  defp owner_receipt(id, orchestrator, scope) do
    case OperatorDecision.operation(id, orchestrator: orchestrator, expected_scope: scope) do
      {:ok, view} ->
        {status, code} = outcome(:reconcile_owner_receipt, {:ok, view})
        target = completed_target(:reconcile_owner_receipt, {:ok, view})
        {:ok, public_receipt(%{"operation_id" => id, "source" => "owner_answer", "action" => "owner_answer", "status" => status, "code" => code, "target" => target})}

      _ ->
        {:error, :not_found}
    end
  end

  defp retain(receipts, %{"operation_id" => id} = receipt) when map_size(receipts) < @retention,
    do: {:ok, Map.put(receipts, id, receipt)}

  defp retain(receipts, receipt) do
    oldest = receipts |> Map.values() |> Enum.reject(&(&1["status"] == "pending")) |> Enum.min_by(&{&1["started_at"], &1["operation_id"]}, fn -> nil end)

    if oldest do
      {:ok, receipts |> Map.delete(oldest["operation_id"]) |> Map.put(receipt["operation_id"], receipt)}
    else
      {:error, :journal_full}
    end
  end

  defp save(path, receipts) do
    case PathSafety.canonicalize(path) do
      {:ok, ^path} -> OperatorState.save(path, %{receipts: receipts})
      _ -> {:error, :unsafe_operations_journal}
    end
  end

  defp restore(path, scope) do
    with {:ok, ^path} <- PathSafety.canonicalize(path),
         {:ok, %{type: :regular, mode: mode, links: 1, size: size}} when size <= @journal_size <- File.lstat(path),
         0 <- Bitwise.band(mode, 0o077),
         {:ok, content} <- File.read(path),
         {:ok, %{"receipts" => receipts}} when is_map(receipts) and map_size(receipts) <= @retention <- Jason.decode(content),
         true <- Enum.all?(receipts, &valid_receipt?(&1, scope)) do
      Map.new(receipts, fn {id, receipt} ->
        {id, interrupted_receipt(receipt)}
      end)
    else
      {:error, :enoent} -> %{}
      _ -> nil
    end
  end

  defp interrupted_receipt(%{"status" => "pending"} = receipt),
    do: Map.merge(receipt, %{"status" => "uncertain", "code" => "interrupted"})

  defp interrupted_receipt(receipt), do: receipt

  defp valid_receipt?(
         {id,
          %{
            "operation_id" => id,
            "source" => "api",
            "status" => status,
            "fingerprint" => fingerprint,
            "started_at" => time,
            "action" => action,
            "target" => target,
            "scope" => scope_id,
            "code" => code
          } = receipt},
         scope
       )
       when status in ["pending", "applied", "rejected", "uncertain"] do
    ids = [id, fingerprint, time, code] ++ List.wrap(receipt["finished_at"])

    Enum.all?(ids, &safe_id?/1) and Map.has_key?(@actions, action) and scope_id == scope.id and
      receipt["profile_id"] in [scope.profile_id, nil] and safe_target?(target)
  end

  defp valid_receipt?(_entry, _scope), do: false

  defp safe_target?(target) when is_map(target) do
    Enum.all?(target, fn {key, value} ->
      key in ["issue_id", "attempt_id", "hold_id", "request_id", "original_operation_id"] and safe_id?(value)
    end)
  end

  defp safe_target?(_target), do: false

  defp finish(receipt, status, code), do: Map.merge(receipt, %{"status" => status, "code" => code, "finished_at" => now()})

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp public_receipt(receipt) do
    receipt
    |> Map.take(~w(operation_id profile_id scope source action target status code started_at finished_at))
    |> Map.put("next_action", next_action(receipt["status"], receipt["code"]))
  end

  defp next_action("pending", _), do: "poll_operation"
  defp next_action("applied", _), do: nil
  defp next_action("uncertain", "owner_receipt_unconfirmed"), do: "reconcile_original_receipt"
  defp next_action("uncertain", _), do: "inspect_current_state"
  defp next_action("rejected", "verification_stale"), do: "refresh_and_verify_source"
  defp next_action("rejected", "legacy_hold_requires_review"), do: "review_hold_in_dashboard"
  defp next_action("rejected", _), do: "refresh_and_inspect_target"

  defp log(receipt) do
    target = receipt["target"] || %{}
    revision = __MODULE__.module_info(:md5) |> Base.encode16(case: :lower)

    Logger.info(
      "operator_operation " <>
        "environment=#{@build_environment} runtime=#{receipt["profile_id"] || "raw"} build_revision=#{revision} " <>
        "source=#{receipt["source"]} action=#{receipt["action"]} status=#{receipt["status"]} code=#{receipt["code"]} " <>
        "operation_id=#{receipt["operation_id"]} issue_id=#{target["issue_id"]} attempt_id=#{target["attempt_id"]} " <>
        "request_id=#{target["request_id"]} original_operation_id=#{target["original_operation_id"]} at=#{receipt["finished_at"] || receipt["started_at"] || now()}"
    )
  end
end
