# Modified for Software Factory.

defmodule SymphonyElixir.Orchestrator do
  @moduledoc """
  Polls the configured issue tracker and dispatches repository copies to Codex-backed workers.
  """

  use GenServer
  require Logger
  import Bitwise, only: [<<<: 2]

  alias SymphonyElixir.{
    AgentRunner,
    BacklogReview,
    BoardQueue,
    Config,
    ManagedProject,
    NativeDelivery,
    OperatorDecision,
    OperatorRequest,
    OperatorScope,
    OperatorState,
    OperatorTelegram,
    Project,
    ProjectMetrics,
    ProjectVerification,
    ProjectWorkflowSettings,
    RunHistory,
    StatusDashboard,
    Tracker,
    Workflow,
    WorkflowCoordinator,
    WorkflowReporting,
    WorkflowStore,
    Workspace
  }

  alias SymphonyElixir.Linear.Client
  alias SymphonyElixir.Tracker.Issue

  @continuation_retry_delay_ms 1_000
  @failure_retry_base_ms 10_000
  @verification_timeout_ms 1_200_000
  @verification_reply_grace_ms 7_000
  @verification_proof_ms 15_000
  @verification_receipt_fields ~w(status code step reason next_action receipt_id attempt_id occurrence_id source_sha256 policy_sha256 finished_at)
  @verification_question "Is the host ready to retry automatic verification?"
  # Slightly above the dashboard render interval so "checking now…" can render.
  @poll_transition_render_delay_ms 20
  @empty_codex_totals %{
    input_tokens: 0,
    output_tokens: 0,
    total_tokens: 0,
    seconds_running: 0
  }

  defmodule State do
    @moduledoc """
    Runtime state for the orchestrator polling loop.
    """

    defstruct [
      :poll_interval_ms,
      :max_concurrent_agents,
      :next_poll_due_at_ms,
      :poll_check_in_progress,
      :tick_timer_ref,
      :tick_token,
      :operator_state_path,
      :operator_state_error,
      :operator_scope_fun,
      :diagnostic_scope,
      :backlog_review_path,
      :backlog_review_fun,
      :backlog_promote_fun,
      hold_for_review: false,
      review_reservations: %{},
      delivery_task: nil,
      queue_review: nil,
      queue_review_task: nil,
      queue_review_generation: 0,
      operator: %{paused: false, holds: %{}, instructions: %{}},
      task_supervisor: SymphonyElixir.TaskSupervisor,
      running: %{},
      completed: MapSet.new(),
      claimed: MapSet.new(),
      blocked: %{},
      decision_leases: %{},
      verification_tasks: %{},
      retry_attempts: %{},
      codex_totals: nil,
      codex_rate_limits: nil
    ]
  end

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    case Config.settings() do
      {:ok, config} ->
        now_ms = System.monotonic_time(:millisecond)
        operator_path = Keyword.get(opts, :operator_state_path, OperatorState.path())

        {operator, operator_error} =
          case OperatorState.load(operator_path) do
            {:ok, saved} -> restore_owner_waits(saved, operator_path)
            {:error, reason} -> {%{OperatorState.default() | paused: true}, reason}
          end

        state = %State{
          poll_interval_ms: config.polling.interval_ms,
          max_concurrent_agents: config.agent.max_concurrent_agents,
          next_poll_due_at_ms: now_ms,
          poll_check_in_progress: false,
          tick_timer_ref: nil,
          tick_token: nil,
          operator_state_path: operator_path,
          operator_state_error: operator_error,
          operator_scope_fun: Keyword.get(opts, :operator_scope_fun),
          hold_for_review: is_map(config.project),
          operator: operator,
          backlog_review_path: Keyword.get(opts, :backlog_review_path, BacklogReview.path()),
          backlog_review_fun: Keyword.get(opts, :backlog_review_fun, &BacklogReview.run/1),
          backlog_promote_fun: Keyword.get(opts, :backlog_promote_fun, &BacklogReview.promote/2),
          queue_review: BacklogReview.load(Keyword.get(opts, :backlog_review_path, BacklogReview.path())),
          task_supervisor: Keyword.get(opts, :task_supervisor, SymphonyElixir.TaskSupervisor),
          codex_totals: @empty_codex_totals,
          codex_rate_limits: nil,
          diagnostic_scope: OperatorScope.observation_id()
        }

        run_terminal_workspace_cleanup(state)
        state = schedule_tick(state, 0)

        {:ok, state}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_info({:tick, tick_token}, %{tick_token: tick_token} = state)
      when is_reference(tick_token) do
    state = refresh_runtime_config(state)

    state = %{
      state
      | poll_check_in_progress: true,
        next_poll_due_at_ms: nil,
        tick_timer_ref: nil,
        tick_token: nil
    }

    notify_dashboard()
    :ok = schedule_poll_cycle_start()
    {:noreply, state}
  end

  def handle_info({:tick, _tick_token}, state), do: {:noreply, state}

  def handle_info(:tick, state) do
    state = refresh_runtime_config(state)

    state = %{
      state
      | poll_check_in_progress: true,
        next_poll_due_at_ms: nil,
        tick_timer_ref: nil,
        tick_token: nil
    }

    notify_dashboard()
    :ok = schedule_poll_cycle_start()
    {:noreply, state}
  end

  def handle_info(:run_poll_cycle, state) do
    state = refresh_runtime_config(state)
    state = maybe_dispatch(state)
    state = schedule_tick(state, state.poll_interval_ms)
    state = %{state | poll_check_in_progress: false}

    notify_dashboard()
    {:noreply, state}
  end

  def handle_info({ref, {:native_delivery, result}}, %{delivery_task: %{ref: ref} = task} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_delivery(%{state | delivery_task: nil}, task, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{delivery_task: %{ref: ref} = task} = state) do
    result =
      if task.hold["delivery"]["phase"] == "sending",
        do: %{"status" => "unknown", "detail" => "Telegram delivery is unconfirmed. Check the paired chat."},
        else: %{"status" => "waiting", "detail" => "The host will reconcile this delivery on the next poll."}

    {:noreply, finish_delivery(%{state | delivery_task: nil}, task, result)}
  end

  def handle_info({ref, result}, %{queue_review_task: %{task: %{ref: ref}} = review} = state) do
    Process.demonitor(ref, [:flush])
    Process.cancel_timer(review.timer)
    state = finish_backlog_review(%{state | queue_review_task: nil}, review, result)
    notify_dashboard()
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{queue_review_task: %{task: %{ref: ref}} = review} = state) do
    Process.cancel_timer(review.timer)
    close_review_port(review)
    state = complete_backlog_review(%{state | queue_review_task: nil}, "error", "Backlog review stopped before a decision. It will retry after the cooldown.")
    notify_dashboard()
    {:noreply, state}
  end

  def handle_info({:backlog_review_timeout, ref}, %{queue_review_task: %{task: %{ref: ref} = task} = review} = state) do
    close_review_port(review)
    Task.shutdown(task, :brutal_kill)
    state = complete_backlog_review(%{state | queue_review_task: nil}, "error", "Backlog review timed out. It will retry after the cooldown.")
    notify_dashboard()
    {:noreply, state}
  end

  def handle_info({:backlog_review_timeout, _ref}, state), do: {:noreply, state}

  def handle_info({:backlog_review_port, pid, port}, %{queue_review_task: %{task: %{pid: pid}} = review} = state) when is_port(port) do
    {:noreply, %{state | queue_review_task: Map.put(review, :port, port)}}
  end

  def handle_info({ref, {:project_verification, result}}, state) when is_reference(ref) do
    {:noreply, finish_verification(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{verification_tasks: tasks} = state) when is_map_key(tasks, ref) do
    {:noreply, finish_verification(state, ref, {:error, :verification_interrupted})}
  end

  def handle_info({:project_verification_timeout, ref}, state) do
    if task = state.verification_tasks[ref], do: Process.exit(task.pid, :kill)
    {:noreply, finish_verification(state, ref, {:error, :verification_timed_out})}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{running: running} = state
      ) do
    case find_issue_id_for_ref(running, ref) do
      nil ->
        leases = Map.reject(state.decision_leases, fn {_id, lease} -> lease.ref == ref end)
        {:noreply, %{state | decision_leases: leases}}

      issue_id ->
        finished_at = DateTime.utc_now()
        state = cancel_verification(state, issue_id)
        state = recover_owner_wait(state, issue_id, "Worker exited before acknowledging the reply")
        {running_entry, state} = pop_running_entry(state, issue_id)
        state = record_session_completion_totals(state, running_entry)
        session_id = running_entry_session_id(running_entry)
        finish_metrics(running_entry, worker_outcome(reason, running_entry), finished_at)

        state =
          cond do
            OperatorRequest.unresolved?(state.operator, issue_id) -> release_issue_claim(state, issue_id)
            running_entry[:verification_declined?] -> release_issue_claim(state, issue_id)
            verification_blocks_retry?(running_entry) -> hold_for_operator_review(state, issue_id, running_entry, nil)
            true -> handle_agent_down(reason, state, issue_id, running_entry, session_id)
          end

        Logger.info("Agent task finished for issue_id=#{issue_id} session_id=#{session_id} reason=#{inspect(exit_label(reason))}")

        notify_dashboard()
        {:noreply, state}
    end
  end

  def handle_info({:worker_runtime_info, issue_id, attempt_id, pid, runtime_info}, state) do
    case state.running[issue_id] do
      %{attempt_id: ^attempt_id, pid: ^pid} = entry ->
        {:noreply, integrate_runtime_info(state, issue_id, entry, runtime_info)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:worker_runtime_info, issue_id, runtime_info}, state)
      when is_binary(issue_id) and is_map(runtime_info) do
    case state.running[issue_id] do
      %{attempt_id: _id} -> {:noreply, state}
      nil -> {:noreply, state}
      entry -> {:noreply, integrate_runtime_info(state, issue_id, entry, runtime_info)}
    end
  end

  def handle_info({:codex_worker_update, issue_id, attempt_id, pid, %{event: _, timestamp: _} = update}, state) do
    case state.running[issue_id] do
      %{attempt_id: ^attempt_id, pid: ^pid} = entry ->
        if update_in_scope?(entry, update) do
          record_attempt_update(entry, update)
          {:noreply, integrate_worker_update(state, issue_id, entry, update)}
        else
          {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:codex_worker_update, issue_id, %{event: _, timestamp: _} = update}, state) do
    case state.running[issue_id] do
      %{attempt_id: _id} -> {:noreply, state}
      nil -> {:noreply, state}
      entry -> {:noreply, integrate_worker_update(state, issue_id, entry, update)}
    end
  end

  def handle_info({:codex_worker_update, _issue_id, _update}, state), do: {:noreply, state}

  def handle_info({:retry_issue, issue_id, retry_token}, state) do
    result =
      case pop_retry_attempt_state(state, issue_id, retry_token) do
        {:ok, attempt, metadata, state} ->
          scope_changed? = metadata.scope_id != OperatorScope.observation_id()

          if scope_changed? or durable_request_pending?(state, issue_id, metadata.scope_id),
            do: {:noreply, release_issue_claim(state, issue_id)},
            else: handle_retry_issue(state, issue_id, attempt, metadata)

        :missing ->
          {:noreply, state}
      end

    notify_dashboard()
    result
  end

  def handle_info({:retry_issue, _issue_id}, state), do: {:noreply, state}

  def handle_info(msg, state) do
    Logger.debug("Orchestrator ignored message: #{inspect(msg)}")
    {:noreply, state}
  end

  defp handle_agent_down(:normal, state, issue_id, running_entry, session_id) do
    cond do
      input_required_blocker?(running_entry) ->
        block_input_required_agent_down(state, issue_id, running_entry, session_id, :normal)

      state.hold_for_review ->
        hold_for_operator_review(state, issue_id, running_entry, running_entry.issue.state)

      true ->
        Logger.info("Agent task completed for issue_id=#{issue_id} session_id=#{session_id}; scheduling active-state continuation check")

        state
        |> complete_issue(issue_id)
        |> schedule_issue_retry(issue_id, 1, %{
          identifier: running_entry.identifier,
          issue_url: running_entry.issue.url,
          delay_type: :continuation,
          scope_id: Map.get(running_entry, :scope_id, OperatorScope.observation_id()),
          worker_settings: Map.get(running_entry, :worker_settings),
          workspace_identifier: Map.get(running_entry, :workspace_identifier),
          worker_host: Map.get(running_entry, :worker_host),
          workspace_path: Map.get(running_entry, :workspace_path)
        })
    end
  end

  defp handle_agent_down(reason, state, issue_id, running_entry, session_id) do
    if input_required_blocker?(running_entry) do
      block_input_required_agent_down(state, issue_id, running_entry, session_id, reason)
    else
      retry_agent_down(state, issue_id, running_entry, session_id, reason)
    end
  end

  defp block_input_required_agent_down(state, issue_id, running_entry, session_id, reason) do
    error = blocker_error(running_entry, "agent exited: #{inspect(exit_label(reason))}")

    Logger.warning("Agent task blocked for issue_id=#{issue_id} issue_identifier=#{running_entry.identifier} session_id=#{session_id}: #{error}")

    block_issue_from_entry(state, issue_id, running_entry, error)
  end

  defp hold_for_operator_review(state, issue_id, entry, completed_state) do
    hold = %{"identifier" => entry.identifier, "reason" => "awaiting_review", "review_state" => completed_state, "held_at" => DateTime.to_iso8601(DateTime.utc_now())}

    hold =
      if NativeDelivery.enabled?(attempt_project(entry)) do
        case state.review_reservations[issue_id] do
          %{"delivery" => %{}} = sealed -> sealed
          _ -> %{hold | "review_state" => nil} |> Map.put("detail", "The run ended before a verified delivery handoff. Inspect its last stage and resume the issue.")
        end
      else
        hold
      end

    operator = %{state.operator | holds: Map.put(state.operator.holds, issue_id, hold)}
    state = %{state | claimed: MapSet.delete(state.claimed, issue_id), review_reservations: Map.delete(state.review_reservations, issue_id)}
    state = if completed_state, do: complete_issue(state, issue_id), else: state

    case update_operator(state, operator) do
      {:reply, {:ok, _}, saved} ->
        saved

      {:reply, {:error, reason}, _} ->
        pause_on_review_write_error(%{state | operator: operator}, issue_id, reason)
    end
  end

  # A fresh process must assume that a dispatched run might already have
  # finished. Save its recovery hold before starting the task. The live
  # scheduler keeps this reservation out of the operator's visible holds.
  defp reserve_review(%State{hold_for_review: false} = state, _issue), do: {:ok, state}

  defp reserve_review(state, issue) do
    reservation = %{"identifier" => issue.identifier, "reason" => "awaiting_review", "held_at" => DateTime.to_iso8601(DateTime.utc_now()), "recovered" => true}

    operator =
      if match?(%{"reason" => "resume_queued"}, state.operator.holds[issue.id]),
        do: OperatorState.release(state.operator, nil, issue.id),
        else: state.operator

    next = %{state | review_reservations: Map.put(state.review_reservations, issue.id, reservation), operator: operator}

    case persist_operator(next, operator) do
      :ok -> {:ok, next}
      {:error, reason} -> {:error, pause_on_review_write_error(state, issue.id, reason)}
    end
  end

  defp clear_review_reservation(state, issue_id) do
    case Map.pop(state.review_reservations, issue_id) do
      {nil, _} ->
        state

      {reservation, remaining} ->
        next = %{state | review_reservations: remaining}

        case persist_operator(next, next.operator) do
          :ok ->
            next

          {:error, reason} ->
            operator = %{state.operator | holds: Map.put_new(state.operator.holds, issue_id, reservation)}
            pause_on_review_write_error(%{next | operator: operator}, issue_id, reason)
        end
    end
  end

  defp pause_on_review_write_error(state, issue_id, reason) do
    Logger.error("Could not persist review state for issue_id=#{issue_id}. Intake paused: #{inspect(reason)}")
    %{state | operator: %{state.operator | paused: true}, operator_state_error: :review_hold_write_failed}
  end

  defp retry_agent_down(state, issue_id, running_entry, session_id, reason) do
    Logger.warning("Agent task exited for issue_id=#{issue_id} session_id=#{session_id} reason=#{inspect(exit_label(reason))}; scheduling retry")

    next_attempt = next_retry_attempt_from_running(running_entry)

    schedule_issue_retry(state, issue_id, next_attempt, %{
      identifier: running_entry.identifier,
      issue_url: running_entry.issue.url,
      error: "agent exited: #{inspect(exit_label(reason))}",
      scope_id: Map.get(running_entry, :scope_id, OperatorScope.observation_id()),
      worker_settings: Map.get(running_entry, :worker_settings),
      workspace_identifier: Map.get(running_entry, :workspace_identifier),
      worker_host: Map.get(running_entry, :worker_host),
      workspace_path: Map.get(running_entry, :workspace_path)
    })
  end

  defp maybe_dispatch(%State{} = state) do
    case capture_admission() do
      {:ok, admission} -> poll_current_scope(state, admission)
      {:error, _reason} -> state
    end
  end

  defp poll_current_scope(state, admission) do
    state =
      state
      |> retire_foreign_claims(admission.scope_id)
      |> reconcile_running_issues(admission)
      |> reconcile_blocked_issues(admission)

    if WorkflowCoordinator.enabled?(admission.settings.project) do
      state = start_pending_delivery(state, admission)

      if ManagedProject.retry_authority() == :draining do
        dispatch_draining_successor(state, admission)
      else
        {_outcome, next} = coordinator_pass(state, admission, :pickup)
        next
      end
    else
      poll_generic_scope(state, admission)
    end
  end

  defp dispatch_draining_successor(state, admission) do
    ids = for id <- Map.keys(Map.get(state.operator, :owner_requests, %{})), draining_successor?(state, id, admission), do: id

    with [id] <- ids,
         {:ok, [%Issue{id: ^id} = issue]} <- fetch_scoped_issues(admission, {:ids, [id]}),
         true <- eligible_issue?(issue, state, admission.settings, admission.scope_id),
         {:ok, refreshed} <- refresh_issue_for_dispatch(issue, state, admission, :retry) do
      do_dispatch_issue(state, refreshed, nil, %{}, Map.put(admission, :draining, true))
    else
      _ -> state
    end
  end

  defp draining_successor?(state, id, admission) do
    project = admission.settings.project["id"]

    is_nil(state.operator_state_error) and
      match?(%{"phase" => "queued", "source" => %{"project_id" => ^project, "issue_id" => ^id}}, get_in(state.operator, [:owner_requests, id])) and
      OperatorRequest.dispatchable?(state.operator, id)
  end

  defp start_pending_delivery(%{delivery_task: nil, operator_state_error: nil} = state, admission) do
    project = admission.settings.project

    with true <- NativeDelivery.enabled?(project),
         {id, hold} <- NativeDelivery.pending(state.operator.holds, project, admission.scope_id) do
      run_delivery_phase(state, admission, id, hold)
    else
      _ -> state
    end
  end

  defp start_pending_delivery(state, _admission), do: state

  defp run_delivery_phase(state, _admission, id, %{"delivery" => %{"phase" => "sending"}} = hold) do
    # A restart interrupted confirmation. Telegram has no idempotency key for sendMessage.
    result = %{"status" => "unknown", "detail" => "Restart interrupted Telegram confirmation. Check the paired chat."}
    save_delivery(state, id, NativeDelivery.record(hold, result))
  end

  defp run_delivery_phase(state, admission, id, %{"delivery" => %{"phase" => "notice"}} = hold) do
    sending = put_in(hold, ["delivery", "phase"], "sending")
    saved = save_delivery(state, id, sending)
    if saved.operator_state_error, do: saved, else: start_delivery_task(saved, admission, id, sending)
  end

  defp run_delivery_phase(state, admission, id, hold), do: start_delivery_task(state, admission, id, hold)

  defp start_delivery_task(state, admission, id, hold) do
    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        {:native_delivery, NativeDelivery.advance(hold["delivery"], admission)}
      end)

    %{state | delivery_task: %{id: id, ref: task.ref, hold: hold}}
  end

  defp finish_delivery(state, task, result) do
    if state.operator.holds[task.id] == task.hold and task.hold["delivery"]["scope"] == OperatorScope.observation_id() do
      saved = save_delivery(state, task.id, NativeDelivery.record(task.hold, result))
      if result["status"] in ~w(prepared progress merged done sent), do: schedule_tick(saved, 0), else: saved
    else
      state
    end
  end

  defp save_delivery(state, id, hold) do
    operator = %{state.operator | holds: Map.put(state.operator.holds, id, hold)}

    case update_operator(state, operator) do
      {:reply, {:ok, _}, saved} ->
        if hold["reason"] == "delivered" and get_in(state.operator.holds, [id, "reason"]) == "delivered", do: %{saved | queue_review_generation: state.queue_review_generation}, else: saved

      {:reply, {:error, reason}, _} ->
        pause_on_review_write_error(state, id, reason)
    end
  end

  defp poll_generic_scope(state, admission) do
    with false <- intake_paused?(state, admission.scope_id),
         {:ok, issues} <- fetch_scoped_issues(admission, :active),
         true <- available_slots(state, admission.settings.agent) > 0 do
      state = choose_issues(issues, state, admission)
      maybe_review_backlog(state, issues, admission.scope_id)
    else
      {:error, :missing_linear_api_token} ->
        Logger.error("Tracker API token missing in WORKFLOW.md")
        state

      {:error, :missing_linear_project_slug} ->
        Logger.error("Tracker project scope missing in WORKFLOW.md")
        state

      {:error, :missing_tracker_kind} ->
        Logger.error("Tracker kind missing in WORKFLOW.md")

        state

      {:error, {:unsupported_tracker_kind, kind}} ->
        Logger.error("Unsupported tracker kind in WORKFLOW.md: #{inspect(kind)}")

        state

      {:error, {:invalid_workflow_config, message}} ->
        Logger.error("Invalid WORKFLOW.md config: #{message}")
        state

      {:error, {:missing_workflow_file, path, reason}} ->
        Logger.error("Missing WORKFLOW.md at #{path}: #{inspect(reason)}")
        state

      {:error, :workflow_front_matter_not_a_map} ->
        Logger.error("Failed to parse WORKFLOW.md: workflow front matter must decode to a map")
        state

      {:error, {:workflow_parse_error, reason}} ->
        Logger.error("Failed to parse WORKFLOW.md: #{inspect(reason)}")
        state

      {:error, reason} ->
        Logger.error("Failed to fetch from issue tracker: #{inspect(reason)}")
        state

      paused_or_full when is_boolean(paused_or_full) ->
        state
    end
  end

  defp reconcile_running_issues(%State{} = state, admission) do
    state
    |> reconcile_stalled_running_issues(admission.settings.codex.stall_timeout_ms)
    |> reconcile_scoped_issues(:running, admission, fn issues, state, ids ->
      issues
      |> reconcile_running_issue_states(state, admission.routing)
      |> reconcile_missing_running_issue_ids(ids, issues)
    end)
  end

  defp reconcile_blocked_issues(%State{} = state, admission) do
    reconcile_scoped_issues(state, :blocked, admission, fn issues, state, ids ->
      issues
      |> reconcile_blocked_issue_states(state, admission.routing)
      |> reconcile_missing_blocked_issue_ids(ids, issues)
    end)
  end

  defp reconcile_scoped_issues(state, field, %{scope_id: scope_id} = admission, reconcile) do
    ids = for {id, entry} <- Map.fetch!(state, field), Map.get(entry, :scope_id, scope_id) == scope_id, do: id

    case ids do
      [] -> state
      ids -> refresh_scoped_issues(state, field, reconcile, admission, ids)
    end
  end

  defp refresh_scoped_issues(state, field, reconcile, admission, ids) do
    case fetch_scoped_issues(admission, {:ids, ids}) do
      {:ok, issues} ->
        reconcile.(issues, state, ids)

      {:error, reason} ->
        Logger.debug("Failed to refresh #{field} issue states: #{inspect(reason)}; keeping existing issues")
        state
    end
  end

  defp capture_admission do
    with {:ok, snapshot} <- WorkflowStore.snapshot(),
         :ok <- Config.validate_settings(snapshot.settings),
         {:ok, root} <- workspace_root(snapshot) do
      {:ok,
       %{
         scope_id: OperatorScope.observation_id(snapshot),
         settings: snapshot.settings,
         workspace_root: root,
         workflow: snapshot.workflow,
         workflow_path: snapshot.path,
         routing: routing(snapshot.settings.tracker)
       }}
    end
  end

  defp workspace_root(%{workspace_root: root}) when is_binary(root), do: {:ok, root}
  defp workspace_root(_snapshot), do: {:error, :workspace_root_unavailable}

  defp fetch_scoped_issues(%{scope_id: scope_id, settings: settings}, query) do
    with :ok <- assert_active_scope(scope_id),
         {:ok, issues} <- fetch_bound_issues(settings.tracker, query),
         :ok <- assert_active_scope(scope_id) do
      {:ok, issues}
    end
  end

  defp assert_active_scope(scope_id) do
    with {:ok, snapshot} <- WorkflowStore.snapshot(),
         true <- OperatorScope.observation_id(snapshot) == scope_id do
      :ok
    else
      _ -> {:error, :scope_changed}
    end
  end

  defp fetch_bound_issues(tracker, :active), do: Tracker.fetch_issues_by_states(tracker.active_states, tracker)
  defp fetch_bound_issues(tracker, :coordinator), do: Client.fetch_coordinator_queue(tracker)
  defp fetch_bound_issues(tracker, :terminal), do: Tracker.fetch_issues_by_states(tracker.terminal_states, tracker)
  defp fetch_bound_issues(tracker, {:ids, ids}), do: Tracker.fetch_issues_by_ids(ids, tracker)

  @doc false
  @spec reconcile_issue_states_for_test([Issue.t()], term()) :: term()
  def reconcile_issue_states_for_test(issues, %State{} = state) when is_list(issues) do
    reconcile_running_issue_states(issues, state, routing(Config.settings!().tracker))
  end

  def reconcile_issue_states_for_test(issues, state) when is_list(issues) do
    reconcile_running_issue_states(issues, state, routing(Config.settings!().tracker))
  end

  @doc false
  @spec reconcile_blocked_issue_states_for_test([Issue.t()], term()) :: term()
  def reconcile_blocked_issue_states_for_test(issues, %State{} = state) when is_list(issues) do
    reconcile_blocked_issue_states(issues, state, routing(Config.settings!().tracker))
  end

  @doc false
  @spec handle_retry_issue_lookup_for_test(Issue.t(), term(), String.t(), non_neg_integer(), map()) ::
          term()
  def handle_retry_issue_lookup_for_test(%Issue{} = issue, %State{} = state, issue_id, attempt, metadata)
      when is_binary(issue_id) and is_integer(attempt) and attempt >= 0 and is_map(metadata) do
    {:ok, admission} = capture_admission()
    {:noreply, updated_state} = handle_retry_issue_lookup(issue, state, issue_id, attempt, metadata, admission)
    updated_state
  end

  @doc false
  @spec should_dispatch_issue_for_test(Issue.t(), term()) :: boolean()
  def should_dispatch_issue_for_test(%Issue{} = issue, %State{} = state) do
    should_dispatch_issue?(issue, state, Config.settings!(), decision_scope_id(state))
  end

  @doc false
  @spec revalidate_issue_for_dispatch_for_test(Issue.t(), ([String.t()] -> term())) ::
          {:ok, Issue.t()} | {:skip, Issue.t() | :missing} | {:error, term()}
  def revalidate_issue_for_dispatch_for_test(%Issue{} = issue, issue_fetcher)
      when is_function(issue_fetcher, 1) do
    revalidate_issue_for_dispatch(issue, issue_fetcher, routing(Config.settings!().tracker))
  end

  @doc false
  @spec sort_issues_for_dispatch_for_test([Issue.t()]) :: [Issue.t()]
  def sort_issues_for_dispatch_for_test(issues) when is_list(issues) do
    sort_issues_for_dispatch(issues)
  end

  @doc false
  @spec select_worker_host_for_test(term(), String.t() | nil) :: String.t() | nil | :no_worker_capacity
  def select_worker_host_for_test(%State{} = state, preferred_worker_host) do
    select_worker_host(state, preferred_worker_host, Config.settings!().worker)
  end

  defp reconcile_running_issue_states([], state, _routing), do: state

  defp reconcile_running_issue_states([issue | rest], state, routing) do
    reconcile_running_issue_states(
      rest,
      reconcile_issue_state(issue, state, routing),
      routing
    )
  end

  defp reconcile_issue_state(%Issue{} = issue, state, routing) do
    cond do
      terminal_issue_state?(issue.state, routing.terminal) ->
        Logger.info("Issue moved to terminal state: #{issue_context(issue)} state=#{issue.state}; stopping active agent")

        terminate_running_issue(state, issue.id, true)

      not Issue.routable?(issue, routing.labels) ->
        Logger.info("Issue no longer routed to this worker: #{issue_context(issue)} assignee=#{inspect(issue.assignee_id)}; stopping active agent")

        terminate_running_issue(state, issue.id, false)

      active_issue_state?(issue.state, routing.active) ->
        refresh_running_issue_state(state, issue)

      true ->
        Logger.info("Issue moved to non-active state: #{issue_context(issue)} state=#{issue.state}; stopping active agent")

        terminate_running_issue(state, issue.id, false)
    end
  end

  defp reconcile_issue_state(_issue, state, _routing), do: state

  defp reconcile_blocked_issue_states([], state, _routing), do: state

  defp reconcile_blocked_issue_states([issue | rest], state, routing) do
    reconcile_blocked_issue_states(
      rest,
      reconcile_blocked_issue_state(issue, state, routing),
      routing
    )
  end

  defp reconcile_blocked_issue_state(%Issue{} = issue, state, routing) do
    cond do
      terminal_issue_state?(issue.state, routing.terminal) ->
        Logger.info("Blocked issue moved to terminal state: #{issue_context(issue)} state=#{issue.state}; releasing block")
        metadata = Map.get(state.blocked, issue.id, %{})
        if cleanup_allowed?(state, issue.id, metadata), do: cleanup_issue_workspace(state, issue, metadata)
        release_issue_claim(state, issue.id)

      not Issue.routable?(issue, routing.labels) ->
        Logger.info("Blocked issue no longer routed to this worker: #{issue_context(issue)} assignee=#{inspect(issue.assignee_id)}; releasing block")
        release_issue_claim(state, issue.id)

      active_issue_state?(issue.state, routing.active) ->
        refresh_blocked_issue_state(state, issue)

      true ->
        Logger.info("Blocked issue moved to non-active state: #{issue_context(issue)} state=#{issue.state}; releasing block")
        release_issue_claim(state, issue.id)
    end
  end

  defp reconcile_blocked_issue_state(_issue, state, _routing), do: state

  defp reconcile_missing_running_issue_ids(%State{} = state, requested_issue_ids, issues)
       when is_list(requested_issue_ids) and is_list(issues) do
    visible_issue_ids =
      issues
      |> Enum.flat_map(fn
        %Issue{id: issue_id} when is_binary(issue_id) -> [issue_id]
        _ -> []
      end)
      |> MapSet.new()

    Enum.reduce(requested_issue_ids, state, fn issue_id, state_acc ->
      if MapSet.member?(visible_issue_ids, issue_id) do
        state_acc
      else
        log_missing_running_issue(state_acc, issue_id)
        terminate_running_issue(state_acc, issue_id, false)
      end
    end)
  end

  defp reconcile_missing_running_issue_ids(state, _requested_issue_ids, _issues), do: state

  defp reconcile_missing_blocked_issue_ids(%State{} = state, requested_issue_ids, issues)
       when is_list(requested_issue_ids) and is_list(issues) do
    visible_issue_ids =
      issues
      |> Enum.flat_map(fn
        %Issue{id: issue_id} when is_binary(issue_id) -> [issue_id]
        _ -> []
      end)
      |> MapSet.new()

    Enum.reduce(requested_issue_ids, state, fn issue_id, state_acc ->
      if MapSet.member?(visible_issue_ids, issue_id) do
        state_acc
      else
        Logger.info("Blocked issue no longer visible during state refresh: issue_id=#{issue_id}; releasing block")
        release_issue_claim(state_acc, issue_id)
      end
    end)
  end

  defp reconcile_missing_blocked_issue_ids(state, _requested_issue_ids, _issues), do: state

  defp log_missing_running_issue(%State{} = state, issue_id) when is_binary(issue_id) do
    case Map.get(state.running, issue_id) do
      %{identifier: identifier} ->
        Logger.info("Issue no longer visible during running-state refresh: issue_id=#{issue_id} issue_identifier=#{identifier}; stopping active agent")

      _ ->
        Logger.info("Issue no longer visible during running-state refresh: issue_id=#{issue_id}; stopping active agent")
    end
  end

  defp log_missing_running_issue(_state, _issue_id), do: :ok

  defp refresh_running_issue_state(%State{} = state, %Issue{} = issue) do
    case Map.get(state.running, issue.id) do
      %{issue: _} = running_entry ->
        %{state | running: Map.put(state.running, issue.id, %{running_entry | issue: issue})}

      _ ->
        state
    end
  end

  defp refresh_blocked_issue_state(%State{} = state, %Issue{} = issue) do
    case Map.get(state.blocked, issue.id) do
      %{issue: _} = blocked_entry ->
        %{state | blocked: Map.put(state.blocked, issue.id, %{blocked_entry | issue: issue})}

      _ ->
        state
    end
  end

  defp terminate_running_issue(%State{} = state, issue_id, cleanup_workspace) do
    case Map.get(state.running, issue_id) do
      nil ->
        release_issue_claim(state, issue_id)

      %{pid: pid, ref: ref, identifier: identifier} = running_entry ->
        finished_at = DateTime.utc_now()
        state = cancel_verification(state, issue_id)
        state = recover_owner_wait(state, issue_id, "Worker stopped before acknowledging the reply")
        state = record_session_completion_totals(state, running_entry)
        finish_metrics(running_entry, :interrupted, finished_at)

        stop_running_task(pid, ref, state.task_supervisor)

        if cleanup_workspace and cleanup_allowed?(state, issue_id, running_entry) do
          cleanup_issue_workspace(state, Map.get(running_entry, :issue, identifier), running_entry)
        end

        clear_review_reservation(
          %{
            state
            | running: Map.delete(state.running, issue_id),
              claimed: MapSet.delete(state.claimed, issue_id),
              blocked: Map.delete(state.blocked, issue_id),
              retry_attempts: Map.delete(state.retry_attempts, issue_id)
          },
          issue_id
        )

      _ ->
        release_issue_claim(state, issue_id)
    end
  end

  defp reconcile_stalled_running_issues(%State{} = state, default_timeout_ms) do
    now = DateTime.utc_now()

    Enum.reduce(state.running, state, fn {issue_id, running_entry}, state_acc ->
      timeout_ms = Map.get(running_entry, :stall_timeout_ms, default_timeout_ms)

      if timeout_ms > 0 do
        maybe_restart_stalled_issue(state_acc, issue_id, running_entry, now, timeout_ms)
      else
        state_acc
      end
    end)
  end

  defp maybe_restart_stalled_issue(state, issue_id, running_entry, now, timeout_ms) do
    if Map.has_key?(state.blocked, issue_id) or verification_in_time?(running_entry) do
      state
    else
      restart_stalled_issue(state, issue_id, running_entry, now, timeout_ms)
    end
  end

  defp restart_stalled_issue(state, issue_id, running_entry, now, timeout_ms) do
    elapsed_ms = stall_elapsed_ms(running_entry, now)

    if is_integer(elapsed_ms) and elapsed_ms > timeout_ms do
      identifier = Map.get(running_entry, :identifier, issue_id)
      session_id = running_entry_session_id(running_entry)

      if input_required_blocker?(running_entry) or verification_blocks_retry?(running_entry) do
        error = blocker_error(running_entry, "stalled for #{elapsed_ms}ms at an unresolved operator checkpoint")

        Logger.warning("Issue blocked: issue_id=#{issue_id} issue_identifier=#{identifier} session_id=#{session_id} elapsed_ms=#{elapsed_ms}; #{error}")

        state
        |> record_session_completion_totals(running_entry)
        |> stop_and_block_issue(issue_id, running_entry, error)
      else
        Logger.warning("Issue stalled: issue_id=#{issue_id} issue_identifier=#{identifier} session_id=#{session_id} elapsed_ms=#{elapsed_ms}; restarting with backoff")

        next_attempt = next_retry_attempt_from_running(running_entry)

        state
        |> terminate_running_issue(issue_id, false)
        |> schedule_issue_retry(issue_id, next_attempt, %{
          identifier: identifier,
          issue_url: running_entry.issue.url,
          scope_id: Map.get(running_entry, :scope_id, OperatorScope.observation_id()),
          worker_settings: Map.get(running_entry, :worker_settings),
          workspace_identifier: Map.get(running_entry, :workspace_identifier),
          error: "stalled for #{elapsed_ms}ms without codex activity"
        })
      end
    else
      state
    end
  end

  defp stall_elapsed_ms(running_entry, now) do
    timestamp = Map.get(running_entry, :last_codex_timestamp) || Map.get(running_entry, :started_at)

    case timestamp do
      %DateTime{} = timestamp ->
        max(0, DateTime.diff(now, timestamp, :millisecond))

      _ ->
        nil
    end
  end

  defp input_required_blocker?(running_entry) when is_map(running_entry) do
    Map.get(running_entry, :last_codex_event) in [:turn_input_required, :approval_required] or
      not is_nil(input_required_completion_outcome(Map.get(running_entry, :completion))) or
      codex_message_method(Map.get(running_entry, :last_codex_message)) ==
        "mcpServer/elicitation/request"
  end

  defp input_required_blocker?(_running_entry), do: false

  defp input_required_completion_outcome(completion) when is_map(completion) do
    outcome = Map.get(completion, :outcome) || Map.get(completion, "outcome")
    normalize_input_required_outcome(outcome)
  end

  defp input_required_completion_outcome(_completion), do: nil

  defp normalize_input_required_outcome(outcome)
       when outcome in [:input_required, :needs_input, :approval_required],
       do: outcome

  defp normalize_input_required_outcome(outcome) when is_binary(outcome) do
    case outcome do
      "input_required" -> :input_required
      "needs_input" -> :needs_input
      "approval_required" -> :approval_required
      _ -> nil
    end
  end

  defp normalize_input_required_outcome(_outcome), do: nil

  defp blocker_error(running_entry, fallback) when is_map(running_entry) do
    codex_event_blocker_error(Map.get(running_entry, :last_codex_event)) ||
      completion_blocker_error(Map.get(running_entry, :completion)) ||
      codex_message_blocker_error(Map.get(running_entry, :last_codex_message)) ||
      fallback
  end

  defp blocker_error(_running_entry, fallback), do: fallback

  defp codex_event_blocker_error(:turn_input_required), do: "codex turn requires operator input"
  defp codex_event_blocker_error(:approval_required), do: "codex turn requires approval"
  defp codex_event_blocker_error(_event), do: nil

  defp completion_blocker_error(completion) do
    case input_required_completion_outcome(completion) do
      outcome when outcome in [:input_required, :needs_input] -> "codex turn requires operator input"
      :approval_required -> "codex turn requires approval"
      nil -> nil
    end
  end

  defp codex_message_blocker_error(message) do
    if codex_message_method(message) == "mcpServer/elicitation/request" do
      "codex MCP elicitation requires operator input"
    end
  end

  defp codex_message_method(%{message: %{"method" => method}}) when is_binary(method), do: method
  defp codex_message_method(%{message: %{method: method}}) when is_binary(method), do: method
  defp codex_message_method(%{"method" => method}) when is_binary(method), do: method
  defp codex_message_method(%{method: method}) when is_binary(method), do: method
  defp codex_message_method(_message), do: nil

  defp terminate_task(pid, task_supervisor) when is_pid(pid) do
    case Task.Supervisor.terminate_child(task_supervisor, pid) do
      :ok ->
        :ok

      {:error, :not_found} ->
        Process.exit(pid, :shutdown)
    end
  end

  defp terminate_task(_pid, _task_supervisor), do: :ok

  defp stop_running_task(pid, ref, task_supervisor) do
    if is_pid(pid) do
      terminate_task(pid, task_supervisor)
    end

    if is_reference(ref) do
      Process.demonitor(ref, [:flush])
    end

    :ok
  end

  defp stop_and_block_issue(%State{} = state, issue_id, running_entry, error) do
    if OperatorRequest.unresolved?(state.operator, issue_id) do
      terminate_running_issue(state, issue_id, false)
    else
      stop_input_required_worker(state, issue_id, running_entry, error)
    end
  end

  defp stop_input_required_worker(state, issue_id, running_entry, error) do
    state = cancel_verification(state, issue_id)
    finish_metrics(running_entry, :interrupted)

    stop_running_task(
      Map.get(running_entry, :pid),
      Map.get(running_entry, :ref),
      state.task_supervisor
    )

    block_issue_from_entry(state, issue_id, running_entry, error)
  end

  defp block_issue_from_entry(%State{} = state, issue_id, running_entry, error) do
    # The reservation is already durable. Expose it so the operator can
    # answer an input-required run immediately, including after a restart.
    {reservation, reservations} = Map.pop(state.review_reservations, issue_id)
    holds = if reservation, do: Map.put_new(state.operator.holds, issue_id, reservation), else: state.operator.holds

    blocked_entry = %{
      issue_id: issue_id,
      scope_id: Map.get(running_entry, :scope_id, OperatorScope.observation_id()),
      worker_settings: Map.get(running_entry, :worker_settings),
      workspace_identifier: Map.get(running_entry, :workspace_identifier),
      identifier: Map.get(running_entry, :identifier, issue_id),
      issue: Map.get(running_entry, :issue),
      worker_host: Map.get(running_entry, :worker_host),
      workspace_path: Map.get(running_entry, :workspace_path),
      session_id: running_entry_session_id(running_entry),
      error: error,
      blocked_at: DateTime.utc_now(),
      last_codex_message: Map.get(running_entry, :last_codex_message),
      last_codex_event: Map.get(running_entry, :last_codex_event),
      last_codex_timestamp: Map.get(running_entry, :last_codex_timestamp)
    }

    %{
      state
      | running: Map.delete(state.running, issue_id),
        review_reservations: reservations,
        operator: %{state.operator | holds: holds},
        retry_attempts: Map.delete(state.retry_attempts, issue_id),
        claimed: MapSet.put(state.claimed, issue_id),
        blocked: Map.put(state.blocked, issue_id, blocked_entry)
    }
  end

  defp choose_issues(issues, state, admission) do
    issues
    |> sort_issues_for_dispatch()
    |> Enum.reduce(state, fn issue, state_acc ->
      if should_dispatch_issue?(issue, state_acc, admission.settings, admission.scope_id) do
        dispatch_issue(state_acc, issue, admission)
      else
        state_acc
      end
    end)
  end

  defp sort_issues_for_dispatch(issues) when is_list(issues) do
    WorkflowCoordinator.ordered(issues)
  end

  defp coordinator_pass(state, admission, mode) do
    state = if mode == :pickup, do: reconcile_queued_resumes(state, admission), else: state
    configured = ProjectWorkflowSettings.admissible?(admission.settings.project)

    cond do
      not configured and not authorized_resume_pending?(state, admission.scope_id) ->
        {%{status: "unavailable", reason: "Check .ai/workflow.json in Workflow settings."}, state}

      mode == :pickup and intake_paused?(state, admission.scope_id) ->
        {%{status: "paused"}, state}

      true ->
        case coordinator_selection(state, admission) do
          {:ok, first, issues} ->
            coordinator_result(first, issues, state, admission, mode)

          {:error, reason} ->
            Logger.warning("Coordinator could not verify the project queue: #{inspect(reason)}")
            {%{status: "unavailable"}, state}
        end
    end
  end

  defp reconcile_queued_resumes(state, admission) do
    holds = OperatorState.holds(state.operator, admission.scope_id)
    ids = for {id, %{"reason" => "resume_queued"}} <- holds, do: id

    with [first | _] <- ids,
         {:ok, issues} <- fetch_scoped_issues(admission, {:ids, ids}),
         operator when operator != state.operator <- Enum.reduce(issues, state.operator, &reconcile_resume/2) do
      case update_operator(state, operator) do
        {:reply, {:ok, _}, saved} -> saved
        {:reply, {:error, reason}, _} -> pause_on_review_write_error(state, first, reason)
      end
    else
      _ -> state
    end
  end

  defp reconcile_resume(issue, operator) do
    hold = operator.holds[issue.id]

    cond do
      not match?(%{"reason" => "resume_queued"}, hold) ->
        operator

      issue.state_type in ["completed", "canceled"] ->
        OperatorState.release(operator, nil, issue.id)

      WorkflowCoordinator.current_resume?(issue, hold) ->
        operator

      true ->
        changed = %{
          "identifier" => issue.identifier,
          "reason" => "awaiting_review",
          "held_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "review_state" => nil,
          "detail" => "Linear changed after you queued this run. Review the issue before resuming."
        }

        OperatorState.stop(operator, nil, issue.id, changed)
    end
  end

  defp authorized_resume_pending?(state, scope_id) do
    Enum.any?(OperatorState.holds(state.operator, scope_id), fn {id, _} ->
      WorkflowCoordinator.authorized_resume?(state.operator, scope_id, id)
    end)
  end

  defp coordinator_selection(state, admission) do
    states = admission.settings.project["delivery_policy"]["states"]
    configured = ProjectWorkflowSettings.admissible?(admission.settings.project)

    eligible? = fn issue ->
      (configured or WorkflowCoordinator.authorized_resume?(state.operator, admission.scope_id, issue)) and
        eligible_issue?(issue, state, admission.settings, admission.scope_id)
    end

    with {:ok, items} <- fetch_scoped_issues(admission, :coordinator),
         {:ok, reviews} <- previous_reviews_outside_queue(state, admission, items) do
      {:ok, WorkflowCoordinator.select(items ++ reviews, state, admission.scope_id, states, eligible?), items}
    end
  end

  # Older holds lack a completion state. Only a fresh, terminal tracker record releases those assignments.
  defp previous_reviews_outside_queue(state, admission, items) do
    seen = MapSet.new(items, & &1.id)

    ids =
      for {id, hold} <- OperatorState.holds(state.operator, admission.scope_id),
          needs_terminal_confirmation?(hold) and not MapSet.member?(seen, id),
          do: id

    fetch_scoped_issues(admission, {:ids, ids})
  end

  defp needs_terminal_confirmation?(%{"reason" => "resume_queued"}), do: true

  defp needs_terminal_confirmation?(%{"reason" => "awaiting_review"} = hold),
    do: not Map.has_key?(hold, "review_state") and hold["recovered"] != true

  defp needs_terminal_confirmation?(_hold), do: false

  defp coordinator_result({:ready, issue}, _issues, state, _admission, :preview) do
    {%{status: "ready", issue: Map.take(issue, [:id, :identifier, :title, :priority])}, state}
  end

  defp coordinator_result({:ready, %{id: id}}, _issues, state, admission, :pickup) do
    # Recheck occupancy, priority and prerequisites immediately before the existing per-issue admission.
    case coordinator_selection(state, admission) do
      {:ok, {:ready, %{id: ^id} = fresh}, _} ->
        next = dispatch_issue(state, fresh, admission)
        status = if Map.has_key?(next.running, id), do: "picked_up", else: "changed"
        {%{status: status, issue: Map.take(fresh, [:id, :identifier, :title, :priority])}, next}

      {:error, _} ->
        {%{status: "unavailable"}, state}

      _ ->
        {%{status: "changed"}, state}
    end
  end

  defp coordinator_result({:busy, owner}, _issues, state, _admission, _mode), do: {%{status: "busy", issue: owner}, state}

  defp coordinator_result(:empty, issues, state, admission, mode) do
    next = if mode == :pickup, do: maybe_review_backlog(state, issues, admission.scope_id), else: state
    {%{status: "empty"}, next}
  end

  defp should_dispatch_issue?(issue, state, settings, scope),
    do: not intake_paused?(state, scope) and eligible_issue?(issue, state, settings, scope)

  defp eligible_issue?(
         %Issue{} = issue,
         %State{running: running, claimed: claimed, blocked: blocked} = state,
         settings,
         scope
       ) do
    candidate_issue?(issue, routing(settings.tracker)) and
      !operator_held?(state, issue.id, scope) and
      !MapSet.member?(claimed, issue.id) and
      !worker_has_issue_workspace?(running, issue) and
      !Map.has_key?(blocked, issue.id) and
      available_slots(state, settings.agent) > 0 and
      state_slots_available?(issue, running, settings.agent) and
      worker_slots_available?(state, nil, settings.worker)
  end

  defp eligible_issue?(_issue, _state, _settings, _scope), do: false

  # A hot reload can keep an old worker alive in the shared legacy workspace.
  defp worker_has_issue_workspace?(running, issue) do
    Map.has_key?(running, issue.id) or Enum.any?(running, fn {_id, entry} -> Map.get(entry, :identifier) == issue.identifier end)
  end

  defp operator_held?(state, id, scope) do
    decision_lease_current?(state, id, scope) or legacy_decision_pending?(state, id, scope) or
      case OperatorState.hold(state.operator, control_scope(state, scope), id) do
        nil -> OperatorRequest.unresolved?(state.operator, id)
        _hold -> not WorkflowCoordinator.authorized_resume?(state.operator, scope, id)
      end
  end

  defp intake_paused?(state, scope \\ nil) do
    OperatorState.paused?(state.operator, control_scope(state, scope || decision_scope_id(state)))
  end

  defp control_scope(%{operator: %{raw_controls: _}}, scope) when is_binary(scope), do: scope
  defp control_scope(_state, _scope), do: nil

  defp state_slots_available?(%Issue{state: issue_state}, running, agent) when is_map(running) do
    limit = Map.get(agent.max_concurrent_agents_by_state, normalize_issue_state(issue_state), agent.max_concurrent_agents)
    used = running_issue_count_for_state(running, issue_state)
    limit > used
  end

  defp state_slots_available?(_issue, _running, _agent), do: false

  defp running_issue_count_for_state(running, issue_state) when is_map(running) do
    normalized_state = normalize_issue_state(issue_state)

    Enum.count(running, fn
      {_id, %{issue: %Issue{state: state_name}}} ->
        normalize_issue_state(state_name) == normalized_state

      _ ->
        false
    end)
  end

  defp candidate_issue?(
         %Issue{
           id: id,
           identifier: identifier,
           title: title,
           state: state_name
         } = issue,
         routing
       )
       when is_binary(id) and is_binary(identifier) and is_binary(title) and is_binary(state_name) do
    Enum.all?([id, identifier, title, state_name], &present_string?/1) and
      Issue.routable?(issue, routing.labels) and
      active_issue_state?(state_name, routing.active) and
      !terminal_issue_state?(state_name, routing.terminal)
  end

  defp candidate_issue?(_issue, _routing), do: false

  defp terminal_issue_state?(state_name, terminal_states) when is_binary(state_name) do
    MapSet.member?(terminal_states, normalize_issue_state(state_name))
  end

  defp terminal_issue_state?(_state_name, _terminal_states), do: false

  defp present_string?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_string?(_value), do: false

  defp active_issue_state?(state_name, active_states) when is_binary(state_name) do
    MapSet.member?(active_states, normalize_issue_state(state_name))
  end

  defp normalize_issue_state(state_name) when is_binary(state_name) do
    String.downcase(String.trim(state_name))
  end

  defp routing(tracker) do
    %{
      active: normalized_states(tracker.active_states),
      terminal: normalized_states(tracker.terminal_states),
      labels: tracker.required_labels
    }
  end

  defp normalized_states(states) do
    states
    |> Enum.map(&normalize_issue_state/1)
    |> Enum.filter(&(&1 != ""))
    |> MapSet.new()
  end

  defp dispatch_issue(%State{} = state, issue, admission) do
    case refresh_issue_for_dispatch(issue, state, admission, :pickup) do
      {:ok, %Issue{} = refreshed_issue} ->
        do_dispatch_issue(state, refreshed_issue, nil, %{}, admission)

      {:skip, _reason} ->
        state

      {:error, _reason} ->
        state
    end
  end

  defp refresh_issue_for_dispatch(issue, state, admission, mode) do
    reader = &fetch_scoped_issues(admission, {:ids, &1})

    case revalidate_issue_for_dispatch(issue, reader, admission.routing) do
      {:ok, %Issue{} = refreshed_issue} ->
        scoped_dispatch_issue(refreshed_issue, state, admission, mode)

      {:skip, :missing} ->
        Logger.info("Skipping dispatch; issue no longer active or visible: #{issue_context(issue)}")
        {:skip, :missing}

      {:skip, %Issue{} = refreshed_issue} ->
        Logger.info("Skipping stale dispatch after issue refresh: #{issue_context(refreshed_issue)} state=#{inspect(refreshed_issue.state)} blocked_by=#{length(refreshed_issue.blocked_by)}")

        {:skip, refreshed_issue}

      {:error, :scope_changed} ->
        {:skip, :scope_changed}

      {:error, reason} ->
        Logger.warning("Skipping dispatch; issue refresh failed for #{issue_context(issue)}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp scoped_dispatch_issue(issue, state, admission, mode) do
    cond do
      assert_active_scope(admission.scope_id) != :ok ->
        {:skip, :scope_changed}

      coordinator_candidate_changed?(issue, state, admission.settings.project, admission.scope_id, mode) ->
        {:skip, :queue_changed}

      state.hold_for_review and normalize_issue_state(issue.state) != "todo" and
          not match?({:ok, _}, Project.inspect_issue(issue, admission.settings.project)) ->
        {:skip, :unowned}

      true ->
        {:ok, issue}
    end
  end

  defp coordinator_candidate_changed?(issue, state, %{"coordinator_enabled" => true, "delivery_policy" => policy}, scope, mode) do
    not issue.dependencies_complete or not WorkflowCoordinator.admission_labels?(issue.labels) or
      (mode == :pickup and issue.state != policy["states"]["todo"] and
         not WorkflowCoordinator.authorized_resume?(state.operator, scope, issue))
  end

  defp coordinator_candidate_changed?(_issue, _state, _profile, _scope, _mode), do: false

  defp do_dispatch_issue(%State{} = state, issue, attempt, metadata, admission) do
    if worker_has_issue_workspace?(state.running, issue) do
      defer_occupied_workspace(state, issue, attempt, metadata)
    else
      dispatch_on_selected_host(state, issue, attempt, metadata, admission)
    end
  end

  # A missing settings file blocks new claims. Retries, operator answers and
  # registered active work can finish under the original launch scope.
  defp check_reservation(state, _issue, attempt, admission) when is_integer(attempt) do
    case retry_blocker(state, admission.scope_id) do
      nil -> :ok
      reason -> {:defer_retry, reason}
    end
  end

  defp check_reservation(state, issue, nil, %{draining: true} = admission) do
    if ManagedProject.retry_authority() == :draining and draining_successor?(state, issue.id, admission),
      do: :ok,
      else: :admission_closed
  end

  defp check_reservation(state, issue, nil, admission) do
    project = admission.settings.project

    if ManagedProject.admitted?() and
         (ProjectWorkflowSettings.admissible?(project) or
            WorkflowCoordinator.authorized_resume?(state.operator, admission.scope_id, issue) or
            (normalize_issue_state(issue.state) != "todo" and match?({:ok, _}, Project.inspect_issue(issue, project)))),
       do: :ok,
       else: :admission_closed
  end

  defp defer_occupied_workspace(state, _issue, nil, _metadata), do: state

  defp defer_occupied_workspace(state, issue, attempt, metadata) do
    identifier = metadata[:identifier] || issue.identifier
    metadata = Map.merge(metadata, %{identifier: identifier, error: "Another worker still owns this workspace"})
    schedule_issue_retry(state, issue.id, attempt + 1, metadata)
  end

  defp dispatch_on_selected_host(state, issue, attempt, metadata, admission) do
    preferred_worker_host = metadata[:worker_host]
    original_workspace = metadata[:workspace_identifier] || metadata[:identifier] || issue.identifier

    case select_worker_host(state, preferred_worker_host, admission.settings.worker) do
      :no_worker_capacity ->
        Logger.debug("No SSH worker slots available for #{issue_context(issue)} preferred_worker_host=#{inspect(preferred_worker_host)}")
        state

      worker_host ->
        with :ok <- check_reservation(state, issue, attempt, admission),
             {:ok, reserved} <- reserve_review(state, issue) do
          spawn_issue_on_worker_host(reserved, issue, attempt, worker_host, admission, original_workspace)
        else
          :admission_closed -> state
          {:defer_retry, reason} -> defer_retry(state, issue, attempt, metadata, reason)
          {:error, paused} -> paused
        end
    end
  end

  defp spawn_issue_on_worker_host(%State{} = state, issue, retry_number, worker_host, admission, original_workspace) do
    scope_id = admission.scope_id
    started_at = DateTime.utc_now()
    attempt_id = WorkflowReporting.id()

    definition_hint = owner_definition_hint(state, issue.id)

    with {:ok, attempt} <- prepare_attempt(issue, attempt_id, admission, definition_hint),
         {:ok, reserved, successor?} <- consume_owner_dispatch(state, attempt),
         {:ok, pid} <- start_worker(reserved, issue, retry_number, worker_host, attempt, successor?) do
      metrics_start(attempt, pid, started_at)
      ref = Process.monitor(pid)

      Logger.info("Dispatching issue to agent: #{issue_context(issue)} pid=#{inspect(pid)} attempt_id=#{attempt.id} worker_host=#{worker_host || "local"}")

      entry = %{
        pid: pid,
        ref: ref,
        attempt_id: attempt.id,
        scope_id: attempt.scope_id,
        worker_settings: workspace_options(attempt),
        stall_timeout_ms: attempt.settings.codex.stall_timeout_ms,
        binding: attempt.binding,
        definition: attempt.definition,
        workflow: nil,
        identifier: issue.identifier,
        workspace_identifier: issue.identifier,
        issue: issue,
        worker_host: worker_host,
        workspace_path: attempt.binding["workspace"],
        session_id: nil,
        last_codex_message: nil,
        last_codex_timestamp: nil,
        last_codex_event: nil,
        codex_app_server_pid: nil,
        codex_input_tokens: 0,
        codex_output_tokens: 0,
        codex_total_tokens: 0,
        codex_last_reported_input_tokens: 0,
        codex_last_reported_output_tokens: 0,
        codex_last_reported_total_tokens: 0,
        turn_count: 0,
        retry_attempt: normalize_retry_attempt(retry_number),
        started_at: started_at
      }

      %{
        reserved
        | diagnostic_scope: diagnostic_scope_after_dispatch(reserved.diagnostic_scope, scope_id),
          running: Map.put(reserved.running, issue.id, entry),
          claimed: MapSet.put(reserved.claimed, issue.id),
          retry_attempts: Map.delete(reserved.retry_attempts, issue.id)
      }
    else
      {:error, :owner_dispatch_stale} ->
        revoke_owner_dispatch(state, issue.id)

      {:error, :owner_state_write_failed, next} ->
        next

      {:worker_start_error, next, attempt, reason} ->
        metrics_start(attempt, self(), started_at)
        finish_metrics(%{attempt_id: attempt.id}, :failed)
        next = recover_owner_wait(next, issue.id, "The authorized successor could not start")
        dispatch_failure(next, issue, retry_number, worker_host, admission, original_workspace, reason)

      {:error, reason} ->
        metrics_start(%{id: attempt_id, binding: %{"project_id" => admission.settings.project["id"], "issue_id" => issue.id}}, self(), started_at)
        finish_metrics(%{attempt_id: attempt_id}, :failed)
        dispatch_failure(state, issue, retry_number, worker_host, admission, original_workspace, reason)
    end
  end

  defp diagnostic_scope_after_dispatch(scope, scope), do: scope
  defp diagnostic_scope_after_dispatch(_original, _current), do: :mixed

  defp start_worker(state, issue, retry_number, worker_host, attempt, successor?) do
    recipient = self()
    attempt = Map.put(attempt, :operator_state_path, state.operator_state_path)

    case Task.Supervisor.start_child(state.task_supervisor, fn ->
           AgentRunner.run(issue, recipient, attempt: retry_number, worker_host: worker_host, runtime_attempt: attempt, owner_successor?: successor?)
         end) do
      {:ok, _} = started -> started
      {:error, reason} -> {:worker_start_error, state, attempt, reason}
    end
  end

  defp dispatch_failure(state, issue, retry_number, worker_host, admission, original_workspace, reason) do
    Logger.error("Unable to dispatch agent for #{issue_context(issue)}: #{inspect(reason)}")
    next_attempt = if is_integer(retry_number), do: retry_number + 1, else: nil

    schedule_issue_retry(state, issue.id, next_attempt, %{
      identifier: issue.identifier,
      issue_url: issue.url,
      error: "Could not prepare the agent workspace or start the task",
      workspace_identifier: original_workspace,
      scope_id: admission.scope_id,
      worker_settings: workspace_options(admission),
      worker_host: worker_host
    })
  end

  defp workspace_options(%{settings: settings, workspace_root: root}), do: [settings: settings, workspace_root: root]

  defp prepare_attempt(issue, attempt_id, admission, definition_hint) do
    with :ok <- assert_active_scope(admission.scope_id),
         {:ok, registration} <- attempt_registration(issue, admission.settings.project) do
      attempt_from_snapshot(admission, registration, issue, attempt_id, definition_hint)
    end
  end

  defp attempt_from_snapshot(admission, registration, issue, attempt_id, definition_hint) do
    %{config: config, prompt_template: prompt} = admission.workflow

    definition =
      case WorkflowReporting.definition(config["workflow_reporting"]) do
        {:ok, definition} -> definition
        :error -> nil
      end

    binding = %{
      "attempt_id" => attempt_id,
      "project_id" => admission.settings.project["id"],
      "issue_id" => issue.id,
      "identifier" => issue.identifier,
      "workspace" => registration["workspace"],
      "workflow_id" => registration["workflow_id"] || admission.workflow_path,
      "definition_id" => bound_definition_id(definition, prompt, admission.settings.project, definition_hint)
    }

    attempt = %{
      id: attempt_id,
      binding: binding,
      definition: definition,
      workflow: {:ok, admission.workflow},
      scope_id: admission.scope_id,
      settings: admission.settings,
      workspace_root: admission.workspace_root
    }

    {:ok, attempt}
  end

  defp attempt_registration(issue, project) do
    if project, do: Project.prepare(issue, project), else: {:ok, %{}}
  end

  defp owner_definition_hint(state, issue_id) do
    case get_in(state.operator, [:owner_requests, issue_id]) do
      %{"phase" => phase, "source" => %{"definition_id" => hint}} when phase != "acknowledged" -> hint
      _ -> nil
    end
  end

  defp bound_definition_id(definition, prompt, %{"compatible_workflow_prompts" => earlier}, hint)
       when is_binary(hint) do
    if Enum.any?(earlier, &(definition_id(definition, &1) == hint)), do: hint, else: definition_id(definition, prompt)
  end

  defp bound_definition_id(definition, prompt, _project, _hint), do: definition_id(definition, prompt)

  defp definition_id(definition, prompt) do
    :crypto.hash(:sha256, :erlang.term_to_binary({definition, prompt})) |> Base.url_encode64(padding: false)
  end

  defp current_project_id do
    case Project.current() do
      %{"id" => id} -> id
      nil -> nil
    end
  end

  defp revalidate_issue_for_dispatch(%Issue{id: issue_id}, issue_fetcher, routing)
       when is_binary(issue_id) and is_function(issue_fetcher, 1) do
    case issue_fetcher.([issue_id]) do
      {:ok, [%Issue{} = refreshed_issue | _]} ->
        if candidate_issue?(refreshed_issue, routing) do
          {:ok, refreshed_issue}
        else
          {:skip, refreshed_issue}
        end

      {:ok, []} ->
        {:skip, :missing}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp revalidate_issue_for_dispatch(issue, _issue_fetcher, _routing), do: {:ok, issue}

  defp complete_issue(%State{} = state, issue_id) do
    %{
      state
      | completed: MapSet.put(state.completed, issue_id),
        retry_attempts: Map.delete(state.retry_attempts, issue_id)
    }
  end

  defp schedule_issue_retry(%State{} = state, issue_id, attempt, metadata)
       when is_binary(issue_id) and is_map(metadata) do
    if OperatorRequest.unresolved?(state.operator, issue_id) do
      release_issue_claim(state, issue_id)
    else
      queue_issue_retry(clear_review_reservation(state, issue_id), issue_id, attempt, metadata)
    end
  end

  defp queue_issue_retry(%State{hold_for_review: true, operator_state_error: error} = state, _issue_id, _attempt, _metadata)
       when not is_nil(error), do: state

  defp queue_issue_retry(state, issue_id, attempt, metadata) do
    previous_retry = Map.get(state.retry_attempts, issue_id, %{attempt: 0})
    next_attempt = if is_integer(attempt), do: attempt, else: previous_retry.attempt + 1
    delay_ms = retry_delay(next_attempt, metadata)
    old_timer = Map.get(previous_retry, :timer_ref)
    retry_token = make_ref()
    due_at_ms = System.monotonic_time(:millisecond) + delay_ms
    identifier = pick_retry_identifier(issue_id, previous_retry, metadata)
    workspace_identifier = metadata[:workspace_identifier] || previous_retry[:workspace_identifier] || identifier
    issue_url = pick_retry_issue_url(previous_retry, metadata)
    error = pick_retry_error(previous_retry, metadata)
    worker_host = pick_retry_worker_host(previous_retry, metadata)
    workspace_path = pick_retry_workspace_path(previous_retry, metadata)

    if is_reference(old_timer) do
      Process.cancel_timer(old_timer)
    end

    timer_ref = Process.send_after(self(), {:retry_issue, issue_id, retry_token}, delay_ms)

    error_suffix = if is_binary(error), do: " error=#{error}", else: ""

    Logger.warning("Retrying issue_id=#{issue_id} issue_identifier=#{identifier} in #{delay_ms}ms (attempt #{next_attempt})#{error_suffix}")

    %{
      state
      | retry_attempts:
          Map.put(state.retry_attempts, issue_id, %{
            attempt: next_attempt,
            timer_ref: timer_ref,
            retry_token: retry_token,
            due_at_ms: due_at_ms,
            scope_id: Map.get(metadata, :scope_id, OperatorScope.observation_id()),
            worker_settings: Map.get(metadata, :worker_settings) || Map.get(previous_retry, :worker_settings),
            identifier: identifier,
            workspace_identifier: workspace_identifier,
            issue_url: issue_url,
            error: error,
            worker_host: worker_host,
            workspace_path: workspace_path
          })
    }
  end

  defp pop_retry_attempt_state(%State{} = state, issue_id, retry_token) when is_reference(retry_token) do
    case Map.get(state.retry_attempts, issue_id) do
      %{attempt: attempt, retry_token: ^retry_token} = retry_entry ->
        metadata = %{
          scope_id: Map.get(retry_entry, :scope_id, OperatorScope.observation_id()),
          worker_settings: Map.get(retry_entry, :worker_settings),
          identifier: Map.get(retry_entry, :identifier),
          workspace_identifier: retry_entry[:workspace_identifier] || retry_entry[:identifier],
          issue_url: Map.get(retry_entry, :issue_url),
          error: Map.get(retry_entry, :error),
          worker_host: Map.get(retry_entry, :worker_host),
          workspace_path: Map.get(retry_entry, :workspace_path)
        }

        {:ok, attempt, metadata, %{state | retry_attempts: Map.delete(state.retry_attempts, issue_id)}}

      _ ->
        :missing
    end
  end

  defp handle_retry_issue(%State{} = state, issue_id, attempt, %{scope_id: scope_id} = metadata) do
    with {:ok, %{scope_id: ^scope_id} = admission} <- capture_admission(),
         {:ok, issues} <- fetch_scoped_issues(admission, {:ids, [issue_id]}) do
      issues
      |> find_issue_by_id(issue_id)
      |> handle_retry_issue_lookup(state, issue_id, attempt, metadata, admission)
    else
      {:ok, _other_scope} ->
        {:noreply, release_issue_claim(state, issue_id)}

      {:error, reason} when reason in [:scope_changed, :workspace_root_restart_required] ->
        {:noreply, release_issue_claim(state, issue_id)}

      {:error, reason} ->
        Logger.warning("Retry poll failed for issue_id=#{issue_id} issue_identifier=#{metadata[:identifier] || issue_id}: #{inspect(reason)}")

        {:noreply,
         schedule_issue_retry(
           state,
           issue_id,
           attempt + 1,
           Map.merge(metadata, %{error: "retry poll failed: #{inspect(reason)}"})
         )}
    end
  end

  defp handle_retry_issue_lookup(%Issue{} = issue, state, issue_id, attempt, metadata, admission) do
    cond do
      terminal_issue_state?(issue.state, admission.routing.terminal) ->
        Logger.info("Issue state is terminal: issue_id=#{issue_id} issue_identifier=#{issue.identifier} state=#{issue.state}; removing associated workspace")

        if cleanup_allowed?(state, issue.id, metadata), do: cleanup_issue_workspace(state, issue, metadata)
        {:noreply, release_issue_claim(state, issue_id)}

      candidate_issue?(issue, admission.routing) ->
        handle_active_retry(state, issue, attempt, metadata, admission)

      true ->
        Logger.debug("Issue left active states, removing claim issue_id=#{issue_id} issue_identifier=#{issue.identifier}")

        {:noreply, release_issue_claim(state, issue_id)}
    end
  end

  defp handle_retry_issue_lookup(nil, state, issue_id, _attempt, _metadata, _admission) do
    Logger.debug("Issue no longer visible, removing claim issue_id=#{issue_id}")
    {:noreply, release_issue_claim(state, issue_id)}
  end

  defp cleanup_issue_workspace(state, issue, metadata) do
    opts = Map.get(metadata, :worker_settings) || []
    host = Map.get(metadata, :worker_host)

    case Map.get(metadata, :workspace_path) do
      workspace when is_binary(workspace) and workspace != "" ->
        Workspace.remove_recorded(workspace, host, opts)

      _ ->
        cleanup_unrecorded_workspace(state, issue, metadata, host, opts)
    end
  end

  defp cleanup_unrecorded_workspace(state, issue, metadata, host, opts) do
    {id, reported_identifier} =
      case issue do
        %{id: id, identifier: identifier} -> {id, identifier}
        identifier -> {nil, identifier}
      end

    identifier = metadata[:workspace_identifier] || metadata[:identifier] || reported_identifier
    other_workers = Map.delete(state.running, id)

    unless worker_has_issue_workspace?(other_workers, %{id: id, identifier: identifier}) do
      Workspace.remove_issue_workspaces(identifier, host, opts)
    end
  end

  defp durable_request_pending?(state, issue_id, scope) do
    native_wait? = OperatorRequest.unresolved?(state.operator, issue_id)
    native_wait? or legacy_decision_pending?(state, issue_id, scope)
  end

  defp cleanup_allowed?(state, issue_id, metadata) do
    scope = Map.get(metadata, :scope_id, decision_scope_id(state))
    is_nil(state.operator_state_error) and not durable_request_pending?(state, issue_id, scope)
  end

  defp run_terminal_workspace_cleanup(%{operator_state_error: error}) when not is_nil(error), do: :ok

  defp run_terminal_workspace_cleanup(state) do
    with {:ok, admission} <- capture_admission(),
         {:ok, issues} <- fetch_scoped_issues(admission, :terminal) do
      metadata = %{scope_id: admission.scope_id, worker_settings: workspace_options(admission)}

      for %Issue{id: id} = issue <- issues, cleanup_allowed?(state, id, metadata) do
        cleanup_issue_workspace(state, issue, metadata)
      end

      :ok
    else
      {:error, reason} ->
        Logger.warning("Skipping startup terminal workspace cleanup; failed to fetch terminal issues: #{inspect(reason)}")
    end
  end

  defp notify_dashboard do
    StatusDashboard.notify_update()
  end

  defp handle_active_retry(state, issue, attempt, metadata, admission) do
    cond do
      decision_lease_current?(state, issue.id, admission.scope_id) ->
        {:noreply, schedule_issue_retry(state, issue.id, attempt, Map.merge(metadata, %{error: "Owner decision is being recorded", delay_type: :failure}))}

      operator_held?(state, issue.id, admission.scope_id) ->
        {:noreply, state}

      true ->
        case retry_blocker(state, admission.scope_id) do
          nil -> do_handle_active_retry(state, issue, attempt, metadata, admission)
          reason -> {:noreply, defer_retry(state, issue, attempt, metadata, reason)}
        end
    end
  end

  # Only an existing scoped retry can use the outgoing activation while new intake is closed.
  defp retry_blocker(state, scope) do
    case ManagedProject.retry_authority() do
      :draining -> if state.operator_state_error, do: "Operator state is unavailable"
      :normal -> if intake_paused?(state, scope), do: "Intake paused"
      :unavailable -> "Project activation is unavailable"
    end
  end

  defp defer_retry(state, issue, attempt, metadata, reason) do
    schedule_issue_retry(state, issue.id, attempt, Map.merge(metadata, %{error: reason, delay_type: :failure}))
  end

  defp do_handle_active_retry(state, issue, attempt, metadata, admission) do
    if not worker_has_issue_workspace?(state.running, issue) and
         dispatch_slots_available?(issue, state, admission.settings.agent) and
         worker_slots_available?(state, metadata[:worker_host], admission.settings.worker) do
      case refresh_issue_for_dispatch(issue, state, admission, :retry) do
        {:ok, %Issue{} = refreshed_issue} ->
          {:noreply, do_dispatch_issue(state, refreshed_issue, attempt, metadata, admission)}

        {:skip, reason} when reason in [:missing, :unowned, :scope_changed, :queue_changed] ->
          {:noreply, release_issue_claim(state, issue.id)}

        {:skip, %Issue{} = refreshed_issue} ->
          handle_retry_issue_lookup(refreshed_issue, state, issue.id, attempt, metadata, admission)

        {:error, reason} ->
          {:noreply,
           schedule_issue_retry(
             state,
             issue.id,
             attempt + 1,
             Map.merge(metadata, %{
               identifier: issue.identifier,
               error: "retry dispatch refresh failed: #{inspect(reason)}"
             })
           )}
      end
    else
      Logger.debug("No available slots for retrying #{issue_context(issue)}; retrying again")

      {:noreply,
       schedule_issue_retry(
         state,
         issue.id,
         attempt + 1,
         Map.merge(metadata, %{
           identifier: issue.identifier,
           error: "no available orchestrator slots"
         })
       )}
    end
  end

  defp retire_foreign_claims(state, scope_id) when is_binary(scope_id) do
    foreign = fn {_id, entry} -> Map.has_key?(entry, :scope_id) and entry.scope_id != scope_id end
    blocked = Map.reject(state.blocked, foreign)

    retry_attempts =
      Map.reject(state.retry_attempts, fn {_id, entry} = pair ->
        if foreign.(pair) do
          cancel_retry_timer(entry)
          true
        else
          false
        end
      end)

    retired =
      Map.keys(Map.drop(state.blocked, Map.keys(blocked))) ++
        Map.keys(Map.drop(state.retry_attempts, Map.keys(retry_attempts)))

    claimed = Enum.reduce(retired, state.claimed, &retire_claim(&2, &1, state.running, blocked, retry_attempts))

    %{state | blocked: blocked, retry_attempts: retry_attempts, claimed: claimed}
  end

  defp retire_foreign_claims(state, _scope_id), do: state

  defp retire_claim(claimed, id, running, blocked, retrying) do
    if Map.has_key?(running, id) or Map.has_key?(blocked, id) or Map.has_key?(retrying, id),
      do: claimed,
      else: MapSet.delete(claimed, id)
  end

  defp cancel_retry_timer(%{timer_ref: timer}) when is_reference(timer), do: Process.cancel_timer(timer)
  defp cancel_retry_timer(_retry), do: :ok

  defp release_issue_claim(%State{} = state, issue_id) do
    state = clear_review_reservation(state, issue_id)
    cancel_retry_timer(state.retry_attempts[issue_id])

    %{
      state
      | claimed: MapSet.delete(state.claimed, issue_id),
        blocked: Map.delete(state.blocked, issue_id),
        retry_attempts: Map.delete(state.retry_attempts, issue_id)
    }
  end

  defp retry_delay(attempt, metadata) when is_integer(attempt) and attempt > 0 and is_map(metadata) do
    if metadata[:delay_type] == :continuation and attempt == 1 do
      @continuation_retry_delay_ms
    else
      settings = (metadata[:worker_settings] || [])[:settings] || Config.settings!()
      max_delay_power = min(attempt - 1, 10)
      min(@failure_retry_base_ms * (1 <<< max_delay_power), settings.agent.max_retry_backoff_ms)
    end
  end

  defp normalize_retry_attempt(attempt) when is_integer(attempt) and attempt > 0, do: attempt
  defp normalize_retry_attempt(_attempt), do: 0

  defp next_retry_attempt_from_running(running_entry) do
    case Map.get(running_entry, :retry_attempt) do
      attempt when is_integer(attempt) and attempt > 0 -> attempt + 1
      _ -> nil
    end
  end

  defp pick_retry_identifier(issue_id, previous_retry, metadata) do
    metadata[:identifier] || Map.get(previous_retry, :identifier) || issue_id
  end

  defp pick_retry_issue_url(previous_retry, metadata) do
    metadata[:issue_url] || Map.get(previous_retry, :issue_url)
  end

  defp pick_retry_error(previous_retry, metadata) do
    metadata[:error] || Map.get(previous_retry, :error)
  end

  defp pick_retry_worker_host(previous_retry, metadata) do
    metadata[:worker_host] || Map.get(previous_retry, :worker_host)
  end

  defp pick_retry_workspace_path(previous_retry, metadata) do
    metadata[:workspace_path] || Map.get(previous_retry, :workspace_path)
  end

  defp maybe_put_runtime_value(running_entry, _key, nil), do: running_entry

  defp maybe_put_runtime_value(running_entry, key, value) when is_map(running_entry) do
    Map.put(running_entry, key, value)
  end

  defp select_worker_host(%State{} = state, preferred_worker_host, worker) do
    case worker.ssh_hosts do
      [] ->
        nil

      hosts ->
        available_hosts = Enum.filter(hosts, &worker_host_slots_available?(state, &1, worker.max_concurrent_agents_per_host))

        cond do
          available_hosts == [] ->
            :no_worker_capacity

          preferred_worker_host_available?(preferred_worker_host, available_hosts) ->
            preferred_worker_host

          true ->
            least_loaded_worker_host(state, available_hosts)
        end
    end
  end

  defp preferred_worker_host_available?(preferred_worker_host, hosts)
       when is_binary(preferred_worker_host) and is_list(hosts) do
    preferred_worker_host != "" and preferred_worker_host in hosts
  end

  defp preferred_worker_host_available?(_preferred_worker_host, _hosts), do: false

  defp least_loaded_worker_host(%State{} = state, hosts) when is_list(hosts) do
    hosts
    |> Enum.with_index()
    |> Enum.min_by(fn {host, index} ->
      {running_worker_host_count(state.running, host), index}
    end)
    |> elem(0)
  end

  defp running_worker_host_count(running, worker_host) when is_map(running) and is_binary(worker_host) do
    Enum.count(running, fn
      {_issue_id, %{worker_host: ^worker_host}} -> true
      _ -> false
    end)
  end

  defp worker_slots_available?(state, preferred_worker_host, worker) do
    select_worker_host(state, preferred_worker_host, worker) != :no_worker_capacity
  end

  defp worker_host_slots_available?(state, worker_host, limit) when is_integer(limit) and limit > 0 do
    running_worker_host_count(state.running, worker_host) < limit
  end

  defp worker_host_slots_available?(_state, _worker_host, _limit), do: true

  defp find_issue_by_id(issues, issue_id) when is_binary(issue_id) do
    Enum.find(issues, fn
      %Issue{id: ^issue_id} ->
        true

      _ ->
        false
    end)
  end

  defp find_issue_id_for_ref(running, ref) do
    running
    |> Enum.find_value(fn {issue_id, %{ref: running_ref}} ->
      if running_ref == ref, do: issue_id
    end)
  end

  defp running_entry_session_id(%{session_id: session_id}) when is_binary(session_id),
    do: session_id

  defp running_entry_session_id(_running_entry), do: "n/a"

  defp issue_context(%Issue{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end

  defp available_slots(%State{} = state, agent) do
    if state.queue_review_task do
      0
    else
      max(agent.max_concurrent_agents - map_size(state.running), 0)
    end
  end

  @spec request_refresh() :: map() | :unavailable
  def request_refresh do
    request_refresh(__MODULE__)
  end

  @spec request_refresh(GenServer.server()) :: map() | :unavailable
  def request_refresh(server) do
    if Process.whereis(server) do
      GenServer.call(server, :request_refresh)
    else
      :unavailable
    end
  end

  @spec snapshot() :: map() | :timeout | :unavailable
  def snapshot, do: snapshot(__MODULE__, 15_000)

  @spec coordinator(GenServer.server(), :preview | :pickup, map()) :: {:ok, map()} | {:error, atom()}
  def coordinator(server, mode, target) when mode in [:preview, :pickup] do
    GenServer.call(server, {:coordinator, mode, target}, 60_000)
  catch
    :exit, _ -> {:error, :operator_call_unconfirmed}
  end

  @spec snapshot(GenServer.server(), timeout()) :: map() | :timeout | :unavailable
  def snapshot(server, timeout) do
    if GenServer.whereis(server) do
      try do
        GenServer.call(server, :snapshot, timeout)
      catch
        :exit, {:timeout, _} -> :timeout
        :exit, _ -> :unavailable
      end
    else
      :unavailable
    end
  end

  @spec scoped_snapshot(GenServer.server(), timeout(), String.t() | :memory | nil) :: map() | :timeout | :unavailable
  def scoped_snapshot(server, timeout, scope_id \\ OperatorScope.observation_id()) do
    with true <- not is_nil(scope_id) and scope_id == OperatorScope.observation_id(),
         %{scope_id: ^scope_id} = state <- snapshot(server, timeout),
         ^scope_id <- OperatorScope.observation_id() do
      scope_snapshot(state, scope_id)
    else
      :timeout -> :timeout
      _ -> :unavailable
    end
  end

  defp snapshot_operator_scope(_state, scope_id) when is_binary(scope_id), do: scope_id
  defp snapshot_operator_scope(state, _scope), do: decision_scope_id(state)

  defp scope_snapshot(snapshot, scope_id) do
    visible = fn key -> Enum.filter(Map.get(snapshot, key, []), &(Map.get(&1, :scope_id) == scope_id)) end
    diagnostics_available? = Map.get(snapshot, :diagnostic_scope) == scope_id

    snapshot
    |> Map.merge(%{
      scope_id: scope_id,
      running: visible.(:running),
      retrying: visible.(:retrying),
      blocked: visible.(:blocked),
      diagnostics_available: diagnostics_available?,
      codex_totals: if(diagnostics_available?, do: Map.get(snapshot, :codex_totals), else: @empty_codex_totals),
      rate_limits: if(diagnostics_available?, do: Map.get(snapshot, :rate_limits))
    })
    |> Map.delete(:queue_review)
  end

  @spec operator_control(GenServer.server(), atom(), map()) :: {:ok, map()} | {:error, term()}
  def operator_control(server, action, params \\ %{}) do
    read_only? = action in [:request_list, :decision_operation_get, :decision_operation_list]

    case GenServer.whereis(server) do
      nil -> {:error, :orchestrator_unavailable}
      pid -> call_operator(pid, action, params, read_only?)
    end
  end

  defp call_operator(pid, action, params, read_only?) do
    timeout = if read_only?, do: 5_000, else: :infinity
    GenServer.call(pid, {:operator_control, action, params}, timeout)
  catch
    :exit, _ -> {:error, if(read_only?, do: :orchestrator_unavailable, else: :operator_call_unconfirmed)}
  end

  @spec decision_reservation(GenServer.server(), atom(), String.t(), reference() | String.t() | nil) ::
          {:ok, reference()} | :ok | {:error, atom()}
  def decision_reservation(server, action, issue_id, token \\ nil) do
    GenServer.call(server, {:decision_reservation, action, issue_id, token}, :infinity)
  catch
    :exit, _ -> {:error, :orchestrator_unavailable}
  end

  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, %{operator: public_operator(status.state, nil)})
    |> Map.drop([:message, :log])
  end

  @doc false
  @spec observe(pid(), String.t(), String.t(), tuple()) :: :ok | {:ok, term()} | {:error, atom()}
  def observe(server, issue_id, attempt_id, event) do
    GenServer.call(server, {:observe, issue_id, attempt_id, event}, :infinity)
  catch
    :exit, _ -> {:error, :runtime_unavailable}
  end

  @doc false
  @spec begin_observation(pid(), String.t(), String.t(), tuple()) :: :gen_server.request_id()
  def begin_observation(server, issue_id, attempt_id, event) do
    :gen_server.send_request(server, {:observe, issue_id, attempt_id, event})
  end

  @impl true
  def handle_call({:observe, issue_id, attempt_id, event}, {pid, _} = from, state) do
    case state.running[issue_id] do
      %{attempt_id: ^attempt_id, pid: ^pid} = entry -> handle_runtime_event(state, entry, event, from)
      _ -> {:reply, {:error, :stale_attempt}, state}
    end
  end

  def handle_call({:decision_reservation, :acquire, id, operation_id}, {owner, _}, state)
      when is_binary(id) and (is_nil(operation_id) or is_binary(operation_id)) do
    scope = decision_scope_id(state)

    with :ok <- ManagedProject.authorize(),
         {:ok, _snapshot} <- WorkflowStore.snapshot(),
         :ok <- decision_reservation_guard(state, id, operation_id, scope) do
      grant_decision_lease(state, id, owner, operation_id, scope)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:decision_reservation, action, id, token}, {owner, _}, state) do
    case Map.get(state.decision_leases, id) do
      %{token: ^token, owner: ^owner, ref: ref} when action == :release ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{state | decision_leases: Map.delete(state.decision_leases, id)}}

      %{token: ^token, owner: ^owner, scope: scope} when action == :validate ->
        result =
          with {:ok, _snapshot} <- WorkflowStore.snapshot(), do: validate_decision_lease(state, id, scope)

        {:reply, result, state}

      _ ->
        {:reply, {:error, :decision_reservation_lost}, state}
    end
  end

  def handle_call({:board_move_to_todo, scope, %{id: id} = item}, _from, state) do
    result =
      with :ok <- ManagedProject.authorize(),
           nil <- state.operator_state_error,
           {:ok, %{scope_id: ^scope, settings: settings}} <- capture_admission(),
           {:ok, %{id: ^scope} = binding, tracker} <- OperatorScope.capture(),
           false <- MapSet.member?(state.claimed, id),
           false <- Map.has_key?(review_operator(state).holds, id) do
        BoardQueue.move(item, binding, tracker, settings.project)
      else
        true -> {:error, :board_issue_blocked}
        _ -> {:error, :scope_unavailable}
      end

    {:reply, result, state}
  end

  def handle_call({:coordinator, mode, target}, _from, state) do
    with {:ok, admission} <- capture_admission(),
         %{"id" => project, "linear_project" => board, "workflow_digest" => workflow} = profile <- admission.settings.project,
         true <- WorkflowCoordinator.enabled?(profile),
         true <- target == %{"project" => project, "board" => board, "workflow" => workflow} do
      {outcome, next} = coordinator_pass(state, admission, mode)

      context = %{
        project: project,
        board: board,
        intake_paused: intake_paused?(next, admission.scope_id),
        poll_interval_ms: next.poll_interval_ms
      }

      {:reply, {:ok, Map.merge(outcome, context)}, next}
    else
      _ -> {:reply, {:error, :wrong_scope}, state}
    end
  end

  def handle_call(:snapshot, _from, state) do
    state = refresh_runtime_config(state)
    scope_id = OperatorScope.observation_id()
    now = DateTime.utc_now()
    now_ms = System.monotonic_time(:millisecond)

    running =
      state.running
      |> Enum.map(fn {issue_id, metadata} ->
        %{
          issue_id: issue_id,
          attempt_id: Map.get(metadata, :attempt_id),
          scope_id: Map.get(metadata, :scope_id),
          workflow: runtime_workflow(metadata),
          identifier: metadata.identifier,
          issue_url: metadata.issue.url,
          state: metadata.issue.state,
          worker_host: Map.get(metadata, :worker_host),
          workspace_path: Map.get(metadata, :workspace_path),
          session_id: metadata.session_id,
          codex_app_server_pid: metadata.codex_app_server_pid,
          codex_input_tokens: metadata.codex_input_tokens,
          codex_output_tokens: metadata.codex_output_tokens,
          codex_total_tokens: metadata.codex_total_tokens,
          turn_count: Map.get(metadata, :turn_count, 0),
          started_at: metadata.started_at,
          last_codex_timestamp: metadata.last_codex_timestamp,
          last_codex_message: metadata.last_codex_message,
          last_codex_event: metadata.last_codex_event,
          runtime_seconds: running_seconds(metadata.started_at, now)
        }
      end)

    retrying =
      state.retry_attempts
      |> Enum.map(fn {issue_id, %{attempt: attempt, due_at_ms: due_at_ms} = retry} ->
        %{
          issue_id: issue_id,
          attempt: attempt,
          scope_id: Map.get(retry, :scope_id),
          due_in_ms: max(0, due_at_ms - now_ms),
          identifier: Map.get(retry, :identifier),
          issue_url: Map.get(retry, :issue_url),
          error: Map.get(retry, :error),
          worker_host: Map.get(retry, :worker_host),
          workspace_path: Map.get(retry, :workspace_path)
        }
      end)

    blocked =
      state.blocked
      |> Enum.map(fn {issue_id, metadata} ->
        %{
          issue_id: issue_id,
          scope_id: Map.get(metadata, :scope_id),
          identifier: Map.get(metadata, :identifier),
          issue_url: blocked_issue_url(metadata),
          state: blocked_issue_state(metadata),
          worker_host: Map.get(metadata, :worker_host),
          workspace_path: Map.get(metadata, :workspace_path),
          session_id: Map.get(metadata, :session_id),
          error: Map.get(metadata, :error),
          blocked_at: Map.get(metadata, :blocked_at),
          last_codex_timestamp: Map.get(metadata, :last_codex_timestamp),
          last_codex_message: Map.get(metadata, :last_codex_message),
          last_codex_event: Map.get(metadata, :last_codex_event)
        }
      end)

    {:reply,
     %{
       running: running,
       retrying: retrying,
       blocked: blocked,
       codex_totals: state.codex_totals,
       scope_id: scope_id,
       diagnostic_scope: state.diagnostic_scope,
       rate_limits: Map.get(state, :codex_rate_limits),
       operator: state |> public_operator(snapshot_operator_scope(state, scope_id)) |> Map.put(:error, state.operator_state_error),
       queue_review: backlog_review_snapshot(state),
       ready_to_release: ready_to_release?(state, snapshot_operator_scope(state, scope_id)),
       release_activity: release_activity(state),
       polling: %{
         checking?: state.poll_check_in_progress == true,
         next_poll_in_ms: next_poll_in_ms(state.next_poll_due_at_ms, now_ms),
         poll_interval_ms: state.poll_interval_ms
       }
     }, state}
  end

  def handle_call(:request_refresh, _from, state) do
    now_ms = System.monotonic_time(:millisecond)
    already_due? = is_integer(state.next_poll_due_at_ms) and state.next_poll_due_at_ms <= now_ms
    coalesced = state.poll_check_in_progress == true or already_due?
    state = if coalesced, do: state, else: schedule_tick(state, 0)

    {:reply,
     %{
       queued: true,
       coalesced: coalesced,
       requested_at: DateTime.utc_now(),
       operations: ["poll", "reconcile"]
     }, state}
  end

  def handle_call({:operator_control, _action, _params} = request, from, state) do
    case WorkflowStore.snapshot() do
      {:ok, _snapshot} -> handle_operator_control(request, from, state)
      {:error, _reason} -> {:reply, {:error, :scope_unavailable}, state}
    end
  end

  defp handle_operator_control({:operator_control, _action, _params}, _from, %{operator_state_error: error} = state)
       when not is_nil(error) do
    {:reply, {:error, error}, state}
  end

  defp handle_operator_control({:operator_control, action, params}, _from, state) when action in [:pause, :continue_intake] do
    with :ok <- authorize_intake(action),
         {:ok, scope} <- admitted_operator_scope(state, params) do
      operator = OperatorState.pause(state.operator, raw_control_scope(state, scope), action == :pause)
      update_operator(state, operator)
    else
      error -> {:reply, error, state}
    end
  end

  defp handle_operator_control({:operator_control, :stop, %{"id" => issue_id, "attempt_id" => attempt_id} = params}, _from, state)
       when is_binary(attempt_id) do
    with {:ok, scope} <- admitted_operator_scope(state, params),
         %{attempt_id: ^attempt_id} = entry <- state.running[issue_id],
         true <- matching_operator_scope?(entry, scope) do
      stop_selected_run(state, issue_id, entry, scope)
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :stale_run}, state}
    end
  end

  defp handle_operator_control({:operator_control, :stop, %{"identifier" => identifier, "started_at" => started_at} = params}, _from, state) do
    with {:ok, scope} <- admitted_operator_scope(state, params),
         {issue_id, entry} <- Enum.find(state.running, &matching_started_run?(&1, identifier, started_at, scope)) do
      stop_selected_run(state, issue_id, entry, scope)
    else
      {:error, _} = error -> {:reply, error, state}
      nil -> {:reply, {:error, :issue_not_running}, state}
    end
  end

  defp handle_operator_control({:operator_control, :request_list, %{"expected_scope" => scope_id}}, _from, state) do
    case owner_project_in_scope(scope_id) do
      {:ok, project} ->
        requests = owner_requests_in_scope(state.operator, project)
        {:reply, {:ok, %{requests: requests, scope_id: scope_id}}, state}

      :unavailable ->
        {:reply, {:error, :scope_unavailable}, state}
    end
  end

  defp handle_operator_control({:operator_control, :request_list, _params}, _from, state) do
    requests =
      case owner_project_in_scope(OperatorScope.observation_id()) do
        {:ok, project} -> owner_requests_in_scope(state.operator, project)
        :unavailable -> %{}
      end

    {:reply, {:ok, %{requests: requests}}, state}
  end

  defp handle_operator_control({:operator_control, :request_reply, %{"source" => source} = params}, _from, state)
       when source in ["browser", "telegram"] do
    source = if source == "browser", do: :browser, else: :telegram

    with :ok <- verify_owner_scope(params),
         :ok <- verify_reply_target(state, params["address"]),
         :ok <- verify_owner_scope(params),
         {:ok, operator, request} <- OperatorRequest.submit(state.operator, params, source),
         {:ok, state} <- save_owner_operator(state, operator, request["source"]["issue_id"]) do
      deliver_owner_reply(state, request)
      view = owner_request_view(state, request)
      log_owner_activity(:reply_saved, view)
      {:reply, {:ok, view}, state}
    else
      {:error, reason, state} -> {:reply, {:error, reason}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp handle_operator_control({:operator_control, :request_queue, %{"address" => %{"issue_id" => issue_id}} = params}, _from, state) do
    with :ok <- authorize_owner_queue(params),
         :ok <- verify_owner_scope(params),
         false <- Map.has_key?(state.running, issue_id),
         {:ok, binding} <- verify_queued_request(state, issue_id, true),
         :ok <- verify_owner_scope(params),
         :ok <- authorize_owner_queue(params),
         {:ok, operator, request} <- OperatorRequest.queue(state.operator, params, binding),
         {:ok, state} <- save_owner_operator(state, operator, issue_id) do
      state = release_issue_claim(state, issue_id) |> schedule_tick(0)
      view = owner_request_view(state, request)
      log_owner_activity(:successor_queued, view)
      {:reply, {:ok, view}, state}
    else
      {:error, reason, state} -> {:reply, {:error, reason}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
      _ -> {:reply, {:error, :stale_request}, state}
    end
  end

  defp handle_operator_control({:operator_control, :release, %{"id" => issue_id} = request}, _from, state) do
    with :ok <- ManagedProject.authorize(),
         {:ok, scope} <- admitted_operator_scope(state, request) do
      release_operator_hold(state, issue_id, request, scope)
    else
      error -> {:reply, error, state}
    end
  end

  defp handle_operator_control({:operator_control, :instruction, %{"id" => issue_id, "text" => text} = params}, _from, state)
       when is_binary(issue_id) and is_binary(text) do
    text = String.trim(text)

    with {:ok, scope} <- admitted_operator_scope(state, params),
         instruction_scope when not is_nil(instruction_scope) <- instruction_scope(state, scope),
         true <- text != "" and byte_size(text) <= 8_000 do
      operator = OperatorState.instruct(state.operator, raw_control_scope(state, scope), issue_id, text)
      update_operator(state, operator)
    else
      nil -> {:reply, {:error, :scope_unavailable}, state}
      false -> {:reply, {:error, :invalid_instruction}, state}
      error -> {:reply, error, state}
    end
  end

  defp handle_operator_control(
         {:operator_control, :legacy_resume_confirmed, %{"id" => id, "lease" => token, "hold" => hold, "note" => note} = params},
         {owner, _},
         state
       ) do
    with %{token: ^token, owner: ^owner, scope: scope} <- state.decision_leases[id],
         {:ok, ^scope} <- admitted_operator_scope(state, params),
         true <- OperatorState.paused?(state.operator, scope),
         ^hold <- OperatorState.hold(state.operator, scope, id),
         true <- is_nil(hold) or (not state.hold_for_review and match?(%{"reason" => "Stopped by operator"}, hold)),
         true <- map_size(state.running) == 0 and not Map.has_key?(state.retry_attempts, id) do
      release_review(state, id, note, scope)
    else
      _ -> {:reply, {:error, :stale_review}, state}
    end
  end

  defp handle_operator_control({:operator_control, :decision_operation_get, %{"id" => id, "scope" => scope}}, _from, state) do
    operations = Map.get(state.operator, :decision_operations, %{})

    case {decision_scope_id(state), operations[id]} do
      {^scope, %{"scope" => ^scope} = entry} when is_binary(scope) -> {:reply, {:ok, entry}, state}
      _ -> {:reply, {:error, :decision_operation_not_found}, state}
    end
  end

  defp handle_operator_control({:operator_control, :decision_operation_list, %{"scope" => scope}}, _from, state) do
    entries =
      if is_binary(scope) and decision_scope_id(state) == scope do
        decisions_in_scope(state.operator, scope)
      else
        []
      end

    {:reply, {:ok, entries}, state}
  end

  defp handle_operator_control(
         {:operator_control, :decision_operation_put, %{"entry" => entry, "token" => token}},
         {owner, _},
         state
       ) do
    with %{"id" => id, "scope" => scope, "item" => %{"id" => issue_id}} when is_binary(scope) <- entry,
         %{token: ^token, owner: ^owner, operation_id: ^id, scope: ^scope} <- state.decision_leases[issue_id],
         ^scope <- decision_scope_id(state),
         false <- is_nil(state.operator_state_path) do
      operations = Map.put(Map.get(state.operator, :decision_operations, %{}), id, entry)
      update_operator(state, Map.put(state.operator, :decision_operations, operations))
    else
      _ ->
        {:reply, {:error, :decision_reservation_lost}, state}
    end
  end

  defp handle_operator_control({:operator_control, _action, _params}, _from, state) do
    {:reply, {:error, :unsupported_operator_action}, state}
  end

  defp decision_reservation_guard(state, id, operation_id, scope) do
    pending = OperatorDecision.pending_for_issue(state.operator, id, scope)

    cond do
      Map.has_key?(state.running, id) or Map.has_key?(state.retry_attempts, id) -> {:error, :issue_active}
      !decision_operation_in_scope?(state.operator, operation_id, scope) -> {:error, :decision_operation_not_found}
      pending != nil and pending != operation_id -> {:error, :decision_operation_pending}
      OperatorRequest.unresolved?(state.operator, id) -> {:error, :owner_reply_pending}
      match?(%{scope: ^scope}, state.decision_leases[id]) -> {:error, :decision_busy}
      true -> :ok
    end
  end

  defp decision_operation_in_scope?(_operator, nil, _scope), do: true

  defp decision_operation_in_scope?(operator, id, scope) when is_binary(scope) do
    case get_in(operator, [:decision_operations, id]) do
      nil -> true
      %{"scope" => ^scope} -> true
      _ -> false
    end
  end

  defp decision_operation_in_scope?(_operator, _id, _scope), do: false

  defp grant_decision_lease(state, id, owner, operation_id, scope) do
    if previous = state.decision_leases[id], do: Process.demonitor(previous.ref, [:flush])
    token = make_ref()
    lease = %{token: token, owner: owner, ref: Process.monitor(owner), operation_id: operation_id, scope: scope}
    {:reply, {:ok, token}, put_in(state.decision_leases[id], lease)}
  end

  defp validate_decision_lease(state, id, scope) do
    cond do
      decision_scope_id(state) != scope -> {:error, :decision_reservation_lost}
      Map.has_key?(state.running, id) or Map.has_key?(state.retry_attempts, id) -> {:error, :operator_unhealthy}
      true -> :ok
    end
  end

  defp decision_lease_current?(state, id, scope) do
    scope = if is_binary(scope), do: scope
    match?(%{scope: ^scope}, state.decision_leases[id])
  end

  defp legacy_decision_pending?(state, id, scope) do
    # Without a verified scope, protect pending work without exposing its identity.
    scope = if is_binary(scope), do: scope
    OperatorDecision.pending_for_issue(state.operator, id, scope) != nil
  end

  defp decision_scope_id(state) do
    effective_scope = state.operator_scope_fun || (&OperatorScope.current/0)

    case effective_scope.() do
      {:ok, %{id: id}} -> id
      _ -> nil
    end
  end

  defp decisions_in_scope(operator, scope) do
    for {_id, %{"scope" => ^scope} = operation} <- Map.get(operator, :decision_operations, %{}), do: operation
  end

  defp handle_runtime_event(
         state,
         %{binding: binding, workflow: nil} = entry,
         {:root, context, workspace, port, thread, supported?, reporting?, app_port},
         _from
       ) do
    issue_id = binding["issue_id"]
    root = Map.merge(binding, %{"workspace" => workspace, "port_id" => port, "thread_id" => thread})

    with true <- valid_root_binding?(binding, context, workspace) and live_port?(app_port, entry.pid),
         {:ok, operator, request} <- OperatorRequest.bind(state.operator, root),
         {:ok, state} <- save_owner_operator(state, operator, issue_id) do
      workflow = WorkflowReporting.new(if(reporting?, do: entry.definition), thread)
      baseline = if supported?, do: :fresh, else: :unsupported
      ProjectMetrics.bind_thread(entry.attempt_id, thread, baseline, DateTime.utc_now())
      entry = Map.merge(entry, %{binding: root, app_port: app_port, workflow: workflow, native_reporting?: supported?, retired_turns: MapSet.new()})
      record_reporting_status(entry, reporting?, supported?)
      {:reply, {:ok, request && request["handle"]}, put_running_entry(state, issue_id, entry)}
    else
      false -> {:reply, {:error, :invalid_root_binding}, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp handle_runtime_event(state, %{binding: %{"port_id" => port, "thread_id" => thread}} = entry, {:turn, port, thread, turn}, _from) do
    if WorkflowReporting.protocol_id?(turn) and not MapSet.member?(entry.retired_turns, turn) do
      state = cancel_verification(state, entry.issue.id)
      entry = state.running[entry.issue.id]
      await_next = MapSet.put(entry.retired_turns, turn)

      entry = %{
        entry
        | binding: Map.put(entry.binding, "turn_id", turn),
          retired_turns: await_next,
          workflow: WorkflowReporting.begin_turn(entry.workflow)
      }

      ProjectMetrics.activity(entry.attempt_id, DateTime.utc_now())
      {:reply, :ok, put_running_entry(state, entry.issue.id, entry)}
    else
      {:reply, {:error, :retired_turn}, state}
    end
  end

  defp handle_runtime_event(
         state,
         %{binding: %{"port_id" => port, "thread_id" => thread, "turn_id" => turn}} = entry,
         {:report, port, thread, turn, call, args, deadline},
         from
       ) do
    cond do
      not live_port?(entry.app_port, entry.pid) or not is_integer(deadline) or System.monotonic_time(:millisecond) >= deadline ->
        {:reply, {:error, :expired_coordinator_call}, state}

      entry.workflow.definition ->
        apply_runtime_report(state, entry, call, args, {from, deadline})

      true ->
        {:reply, {:error, :reporting_unavailable}, state}
    end
  end

  defp handle_runtime_event(
         state,
         %{binding: %{"port_id" => port, "turn_id" => turn}, native_reporting?: true} = entry,
         {:notification, port, turn, notification, %DateTime{} = at},
         _from
       ) do
    observe_thread_total(entry, notification, at)
    {workflow, lookups} = WorkflowReporting.notification(entry.workflow, notification, turn)
    entry = update_native_workflow(entry, workflow, at)
    {:reply, {:ok, lookups}, put_running_entry(state, entry.issue.id, entry)}
  end

  defp handle_runtime_event(state, %{binding: %{"port_id" => port, "turn_id" => turn}, native_reporting?: true} = entry, {:thread_read, port, turn, id, thread}, _from) do
    workflow = WorkflowReporting.lookup_result(entry.workflow, id, thread)
    entry = update_native_workflow(entry, workflow, DateTime.utc_now())
    {:reply, :ok, put_running_entry(state, entry.issue.id, entry)}
  end

  defp handle_runtime_event(state, %{binding: %{"port_id" => port, "thread_id" => thread, "turn_id" => turn}} = entry, {:port_loss, port, thread, turn, _reason}, _from) do
    state = cancel_verification(state, entry.issue.id)
    state = recover_owner_wait(state, entry.issue.id, "The Codex session ended before acknowledging the reply")
    {:reply, :ok, state}
  end

  defp handle_runtime_event(state, entry, {:finished, outcome, %DateTime{} = at}, _from) when outcome in [:completed, :failed, :interrupted] do
    issue_id = entry.issue.id
    state = cancel_verification(state, issue_id)
    entry = state.running[issue_id]
    unresolved_handoff? = OperatorRequest.unresolved?(state.operator, issue_id) or is_map(entry[:verification])
    interrupted? = verification_blocks_retry?(entry) or (outcome == :completed and unresolved_handoff?)
    outcome = Map.get(entry, :terminal_outcome, if(interrupted?, do: :interrupted, else: outcome))
    state = seal_native_delivery(state, entry, outcome)
    finish_metrics(entry, outcome, at)
    {:reply, {:ok, outcome}, put_running_entry(state, issue_id, Map.put(entry, :terminal_outcome, outcome))}
  end

  defp handle_runtime_event(state, _entry, _event, _from), do: {:reply, {:error, :wrong_port_or_turn}, state}

  defp seal_native_delivery(state, entry, :completed) do
    project = attempt_project(entry)

    with true <- NativeDelivery.enabled?(project),
         :ok <- verification_scope(entry, project),
         {:ok, job} <- NativeDelivery.handoff(entry, project) do
      hold = %{"identifier" => entry.identifier, "reason" => "native_delivery", "delivery" => job, "held_at" => DateTime.to_iso8601(DateTime.utc_now()), "detail" => "Checking the signed-off source."}
      next = %{state | review_reservations: Map.put(state.review_reservations, entry.issue.id, hold)}

      case persist_operator(next, next.operator) do
        :ok -> next
        {:error, reason} -> pause_on_review_write_error(state, entry.issue.id, reason)
      end
    else
      _ -> state
    end
  end

  defp seal_native_delivery(state, _entry, _outcome), do: state

  defp live_port?(port, pid) when is_port(port) and is_pid(pid) do
    Port.info(port, :connected) == {:connected, pid} and Process.alive?(pid)
  end

  defp live_port?(_port, _pid), do: false

  defp record_reporting_status(%{definition: definition} = entry, reporting?, supported?) when is_map(definition) do
    observation =
      cond do
        reporting? -> {"Workflow reporting bound", "Codex 0.169.0"}
        supported? -> {"Workflow reporting unavailable", "The AppServer did not accept the reporting tool"}
        true -> {"Workflow reporting unavailable", "The AppServer did not identify a supported capability"}
      end

    RunHistory.record_workflow(entry.attempt_id, WorkflowReporting.public(entry.workflow), observation)
  end

  defp record_reporting_status(entry, _reporting, _supported),
    do: RunHistory.record_workflow(entry.attempt_id, WorkflowReporting.public(entry.workflow), nil)

  defp valid_root_binding?(%{"project_id" => nil}, nil, _workspace), do: true

  defp valid_root_binding?(binding, %{"project" => project, "delivery" => registration}, workspace) do
    binding["project_id"] == project["id"] and binding["workspace"] == workspace and
      Enum.all?(~w(issue_id identifier workspace workflow_id), &(binding[&1] == registration[&1]))
  end

  defp valid_root_binding?(_binding, _context, _workspace), do: false

  defp apply_runtime_report(state, entry, _call, %{"type" => "stage_enter", "stage" => stage} = args, request) do
    project = attempt_project(entry)

    if ProjectVerification.configured?(project, stage) do
      with :ok <- verification_scope(entry, project),
           :ok <- verification_owner_gate(state, entry),
           {:ok, workflow, %{"occurrence_id" => id}, checkpoint} <- report_workflow(entry, args) do
        entry = observe_public_report(entry, workflow, checkpoint)

        verification = %{
          occurrence_id: id,
          retry_id: nil,
          approval_request_id: nil,
          task_ref: nil,
          receipt: nil,
          retryable?: false
        }

        start_verification(state, Map.put(entry, :verification, verification), request, :run)
      else
        {:error, _} = error -> {:reply, error, state}
      end
    else
      commit_workflow_report(state, entry, args)
    end
  end

  defp apply_runtime_report(state, entry, _call, %{"type" => "verification_retry", "occurrence_id" => id} = args, request)
       when map_size(args) == 2 do
    with :ok <- verification_owner_gate(state, entry),
         %{occurrence_id: ^id, task_ref: nil, retryable?: true, retry_id: used} = verification <- entry[:verification],
         :ok <- verification_scope(entry, attempt_project(entry)),
         {:ok, receipt_id} <- verification_owner_receipt(state, entry, id, used) do
      verification = %{verification | retry_id: receipt_id, approval_request_id: nil, receipt: nil, retryable?: false}
      start_verification(state, %{entry | verification: verification}, request, :run)
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :verification_retry_not_allowed}, state}
    end
  end

  defp apply_runtime_report(state, entry, _call, %{"type" => "stage_finish", "occurrence_id" => id} = args, request) do
    case entry[:verification] do
      %{occurrence_id: ^id} = verification ->
        case verification_scope(entry, attempt_project(entry)) do
          :ok -> finish_verified_stage(state, entry, verification, args, request)
          {:error, _} = error -> {:reply, error, state}
        end

      _ ->
        commit_workflow_report(state, entry, args)
    end
  end

  defp apply_runtime_report(state, entry, call, %{"type" => "owner_ask", "occurrence_id" => occurrence} = args, _request) do
    {args, purpose} = owner_question(entry, args)

    with true <- is_binary(occurrence) and entry.workflow.current_occurrence_id == occurrence,
         false <- verification_pending?(entry),
         :ok <- if(purpose, do: verification_scope(entry, attempt_project(entry)), else: :ok),
         {:ok, operator, request} <- OperatorRequest.open(state.operator, entry.binding, args, call, purpose),
         {:ok, state} <- save_owner_operator(state, operator, entry.issue.id) do
      entry = if purpose, do: put_in(entry.verification.approval_request_id, request["question"]["id"]), else: entry
      entry = observe_public_report(entry, entry.workflow, {"Owner reply requested", ""})
      {:reply, {:ok, :defer}, put_running_entry(state, entry.issue.id, entry)}
    else
      {:error, reason, state} -> {:reply, {:error, reason}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
      true -> {:reply, {:error, :verification_in_progress}, state}
      _ -> {:reply, {:error, :stale_occurrence}, state}
    end
  end

  defp apply_runtime_report(state, entry, _call, %{"type" => "answer_read", "handle" => handle} = args, _request) when map_size(args) == 2 do
    persist_owner_transition(state, entry, OperatorRequest.read(state.operator, entry.binding, handle), nil)
  end

  defp apply_runtime_report(state, entry, _call, %{"type" => "answer_ack", "handle" => handle, "receipt_id" => receipt} = args, _request) when map_size(args) == 3 do
    result = OperatorRequest.ack(state.operator, entry.binding, handle, receipt)
    acknowledge_owner_report(state, entry, result)
  end

  defp apply_runtime_report(state, entry, _call, args, _request), do: commit_workflow_report(state, entry, args)

  defp report_workflow(entry, args), do: WorkflowReporting.report(entry.workflow, args, DateTime.utc_now() |> DateTime.to_iso8601())

  defp commit_workflow_report(state, entry, args) do
    case report_workflow(entry, args) do
      {:ok, workflow, reply, observation} ->
        next = observe_public_report(entry, workflow, observation)
        next = if next[:verification] && next.verification.occurrence_id != workflow.current_occurrence_id, do: Map.delete(next, :verification), else: next
        {:reply, {:ok, reply}, put_running_entry(state, entry.issue.id, next)}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp finish_verified_stage(state, _entry, %{task_ref: ref}, _args, _request) when is_reference(ref),
    do: {:reply, {:error, :verification_in_progress}, state}

  defp finish_verified_stage(state, entry, %{receipt: %{"status" => "passed"}}, %{"outcome" => "completed"} = args, request) do
    with :ok <- verification_owner_gate(state, entry),
         {:ok, _, _, _} <- report_workflow(entry, args) do
      start_verification(state, entry, request, {:confirm, args})
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp finish_verified_stage(state, entry, %{receipt: %{"status" => "failed"} = receipt}, %{"outcome" => "failed"} = args, _request),
    do: commit_host_stage_report(state, entry, args, receipt)

  defp finish_verified_stage(state, _entry, _verification, %{"outcome" => "skipped"}, _request),
    do: {:reply, {:error, :verification_required}, state}

  defp finish_verified_stage(state, entry, %{receipt: %{"status" => "passed"}}, args, _request),
    do: commit_workflow_report(state, entry, args)

  defp finish_verified_stage(state, entry, %{occurrence_id: id, retry_id: used, receipt: %{"status" => "blocked"} = receipt}, %{"outcome" => "blocked"} = args, _request) do
    case verification_owner_receipt(state, entry, id, used) do
      {:ok, _} -> commit_host_stage_report(state, entry, args, receipt)
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp finish_verified_stage(state, entry, %{receipt: %{"status" => "interrupted"} = receipt}, %{"outcome" => "interrupted"} = args, _request),
    do: commit_host_stage_report(state, entry, args, receipt)

  defp finish_verified_stage(state, _entry, _verification, _args, _request),
    do: {:reply, {:error, :verification_required}, state}

  defp commit_host_stage_report(state, entry, args, receipt) do
    if Map.keys(args) -- ~w(type occurrence_id outcome reason next_action) == [] do
      commit_workflow_report(state, entry, host_stage_args(args, receipt))
    else
      {:reply, {:error, :invalid_report}, state}
    end
  end

  defp host_stage_args(args, receipt) do
    details = receipt |> public_verification_receipt() |> Map.take(~w(reason next_action)) |> Map.reject(fn {_key, value} -> is_nil(value) end)
    args |> Map.drop(~w(reason next_action)) |> Map.merge(details)
  end

  defp attempt_project(entry), do: get_in(entry, [:worker_settings, :settings, Access.key(:project)])

  defp verification_scope(%{scope_id: scope, worker_host: nil, binding: %{"project_id" => id}}, %{"id" => id})
       when is_binary(scope) and is_binary(id) do
    case OperatorScope.current() do
      {:ok, %{id: ^scope, kind: :profile, profile_id: ^id}} -> :ok
      _ -> {:error, :verification_scope_changed}
    end
  end

  defp verification_scope(_entry, _project), do: {:error, :verification_scope_changed}

  defp owner_question(%{verification: %{receipt: %{"status" => "blocked"} = receipt, retryable?: retryable?}}, args) do
    receipt = public_verification_receipt(receipt)
    detail = [receipt["reason"], receipt["next_action"]] |> Enum.reject(&is_nil/1) |> Enum.join(" ") |> String.replace("```", "")
    question = @verification_question <> "\n\n" <> String.slice(detail, 0, 320)
    label = if retryable?, do: "Retry the checks", else: "Start a fresh QA check"
    ready = if retryable?, do: "The host is ready to retry this check.", else: "The host is ready for a new QA occurrence."

    options = [
      %{"number" => 1, "label" => label, "description" => ready},
      %{"number" => 2, "label" => "Keep the issue on hold", "description" => "The host still needs attention."}
    ]

    {%{"kind" => "numbered", "occurrence_id" => args["occurrence_id"], "question" => question, "options" => options}, :automatic_verification}
  end

  defp owner_question(_entry, args), do: {args, nil}

  defp verification_owner_gate(_state, %{verification_declined?: true}), do: {:error, :verification_owner_held}

  defp verification_owner_gate(state, entry) do
    attempt = entry.attempt_id

    case get_in(state.operator, [:owner_requests, entry.issue.id]) do
      %{"phase" => phase} when phase != "acknowledged" ->
        {:error, :verification_owner_reply_required}

      %{
        "phase" => "acknowledged",
        "purpose" => "automatic_verification",
        "recipient" => %{"attempt_id" => ^attempt},
        "receipt" => %{"answer" => "2"}
      } ->
        {:error, :verification_owner_held}

      _ ->
        :ok
    end
  end

  defp verification_owner_receipt(state, entry, occurrence, used) do
    binding = entry.binding
    request_id = entry.verification.approval_request_id

    case get_in(state.operator, [:owner_requests, entry.issue.id]) do
      %{
        "phase" => "acknowledged",
        "purpose" => "automatic_verification",
        "source" => ^binding,
        "question" => %{"occurrence_id" => ^occurrence, "id" => ^request_id},
        "receipt" => %{"id" => id, "answer" => "1"}
      }
      when is_binary(id) and id != used ->
        {:ok, id}

      _ ->
        {:error, :verification_owner_reply_required}
    end
  end

  defp start_verification(state, entry, {from, turn_deadline}, mode) do
    now = System.monotonic_time(:millisecond)
    budget = if mode == :run, do: @verification_timeout_ms + @verification_reply_grace_ms, else: @verification_proof_ms
    deadline = min(turn_deadline, now + budget)
    timeout = max(1, deadline - now - @verification_reply_grace_ms)

    case verification_task(state.task_supervisor, entry, mode, {timeout, deadline}) do
      {:ok, task} ->
        job = %{
          pid: task.pid,
          timer: Process.send_after(self(), {:project_verification_timeout, task.ref}, max(0, deadline - now)),
          issue_id: entry.issue.id,
          occurrence_id: entry.verification.occurrence_id,
          authority: verification_authority(entry),
          from: from,
          mode: mode,
          deadline: deadline,
          turn_deadline: turn_deadline
        }

        verification = Map.merge(entry.verification, %{task_ref: task.ref, deadline: deadline})
        entry = %{entry | verification: verification}
        entry = if mode == :run, do: observe_public_report(entry, entry.workflow, {"Automatic verification started", "Occurrence #{job.occurrence_id}"}), else: entry
        state = put_in(state.verification_tasks[task.ref], job)
        {:noreply, put_running_entry(state, entry.issue.id, entry)}

      {:error, reason} ->
        apply_verification_result(state, entry, mode, {:error, reason})
    end
  end

  defp verification_task(supervisor, entry, mode, timing) do
    owner = self()
    check = fn -> {:project_verification, guarded_verification(owner, entry, mode, timing)} end
    task = Task.Supervisor.async_nolink(supervisor, check)
    {:ok, task}
  rescue
    RuntimeError -> {:error, :verification_unavailable}
  catch
    :exit, _ -> {:error, :verification_unavailable}
  end

  defp guarded_verification(owner, entry, mode, {timeout, deadline}) do
    task = self()

    watcher =
      spawn(fn ->
        finished = Process.monitor(task)
        Process.monitor(owner)
        Process.monitor(entry.pid)
        :erlang.monitor(:port, entry.app_port)
        send(task, {:verification_watched, self()})

        receive do
          {:DOWN, ^finished, :process, ^task, _reason} -> :ok
          {:DOWN, _ref, _type, _target, _reason} -> Process.exit(task, :kill)
        end
      end)

    receive do
      {:verification_watched, ^watcher} ->
        project = attempt_project(entry)

        with true <- System.monotonic_time(:millisecond) < deadline,
             true <- Process.alive?(owner) and live_port?(entry.app_port, entry.pid),
             :ok <- verification_scope(entry, project) do
          run_verification(entry, project, mode, timeout)
        else
          _ -> {:error, :verification_interrupted}
        end
    end
  end

  defp run_verification(entry, project, :run, timeout) do
    verification = entry.verification

    ProjectVerification.run(project, entry.issue, entry.binding, verification.occurrence_id, entry.attempt_id,
      timeout_ms: timeout,
      retry_id: verification.retry_id
    )
  end

  defp run_verification(entry, project, {:confirm, _args}, _timeout),
    do: ProjectVerification.current?(project, entry.issue, entry.binding, entry.verification.receipt)

  defp finish_verification(state, ref, result) do
    case take_verification(state, ref) do
      {nil, state} ->
        state

      {job, state} ->
        {reply, state} = settle_verification(state, ref, job, result)
        GenServer.reply(job.from, reply)
        state
    end
  end

  defp settle_verification(state, ref, job, result) do
    occurrence = job.occurrence_id

    case state.running[job.issue_id] do
      %{workflow: %{current_occurrence_id: ^occurrence}, verification: %{task_ref: ^ref} = active} = entry ->
        entry = %{entry | verification: %{active | task_ref: nil}}

        cond do
          verification_authority(entry) != job.authority or not live_port?(entry.app_port, entry.pid) or
              System.monotonic_time(:millisecond) >= job.turn_deadline ->
            {{:error, :expired_coordinator_call}, interrupt_verification(state, entry)}

          verification_scope(entry, attempt_project(entry)) != :ok ->
            {{:error, :verification_scope_changed}, interrupt_verification(state, entry)}

          true ->
            result = current_verification_result(result, job.deadline)
            {:reply, reply, state} = apply_verification_result(state, entry, job.mode, result)
            {reply, state}
        end

      _ ->
        {{:error, :stale_occurrence}, state}
    end
  end

  defp current_verification_result(result, deadline) do
    if System.monotonic_time(:millisecond) < deadline, do: result, else: {:error, :verification_timed_out}
  end

  defp apply_verification_result(state, entry, :run, result) do
    id = entry.verification.occurrence_id
    attempt = entry.attempt_id

    {receipt, retryable?} =
      case result do
        {:ok, %{"status" => status, "occurrence_id" => ^id, "attempt_id" => ^attempt} = result} when status in ~w(passed failed blocked interrupted) ->
          {result, ProjectVerification.retryable?(result)}

        {:error, reason} ->
          {verification_problem(reason), false}

        _ ->
          {verification_problem(:verification_unavailable), false}
      end

    state = record_verification(state, entry, receipt, retryable?)
    view = receipt |> public_verification_receipt() |> Map.put("retry_allowed", retryable?)
    {:reply, {:ok, %{"occurrence_id" => id, "verification" => view}}, state}
  end

  defp apply_verification_result(state, entry, {:confirm, args}, true) do
    commit_workflow_report(state, Map.put(entry, :landing_receipt, entry.verification.receipt), args)
  end

  defp apply_verification_result(state, entry, {:confirm, _args}, _result) do
    state = record_verification(state, entry, verification_problem(:verification_stale), false)
    {:reply, {:error, :verification_stale}, state}
  end

  defp verification_problem(:verification_stale) do
    %{
      "status" => "blocked",
      "code" => "verification_stale",
      "reason" => "The passing host receipt no longer matches the current QA source or policy.",
      "next_action" => "Review the change with the owner, then enter a new QA occurrence."
    }
  end

  defp verification_problem(reason) when reason in [:verification_interrupted, :verification_timed_out] do
    %{
      "status" => "interrupted",
      "code" => Atom.to_string(reason),
      "reason" => "The host check ended before it recorded an acceptance result.",
      "next_action" => "Check the host and enter a new QA occurrence when ready."
    }
  end

  defp verification_problem(:verification_busy) do
    %{
      "status" => "blocked",
      "code" => "verification_busy",
      "reason" => "Another host check is already running for this project.",
      "next_action" => "Wait for the active check, then ask the owner to confirm a new QA occurrence."
    }
  end

  defp verification_problem(_reason) do
    %{
      "status" => "blocked",
      "code" => "verification_unavailable",
      "reason" => "The host could not create a source-bound verification receipt.",
      "next_action" => "Ask the owner to check the host setup before opening a new QA occurrence."
    }
  end

  defp record_verification(state, entry, receipt, retryable?) do
    verification = %{entry.verification | receipt: receipt, retryable?: retryable?, approval_request_id: nil}
    receipt = public_verification_receipt(receipt)
    reference = if receipt["receipt_id"], do: "Host receipt #{receipt["receipt_id"]}"
    detail = ["Occurrence #{verification.occurrence_id}", receipt["step"], receipt["reason"], receipt["next_action"], reference]
    detail = detail |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
    checkpoint = {"Automatic verification " <> receipt["status"], detail}
    entry = observe_public_report(%{entry | verification: verification}, entry.workflow, checkpoint)
    put_running_entry(state, entry.issue.id, entry)
  end

  defp verification_authority(entry), do: Map.take(entry, [:pid, :scope_id, :binding, :app_port])

  defp public_verification_receipt(receipt) do
    Enum.reduce(~w(step reason next_action), Map.take(receipt, @verification_receipt_fields), fn field, view ->
      case view[field] do
        text when is_binary(text) -> Map.put(view, field, RunHistory.safe_text(text))
        _ -> view
      end
    end)
  end

  defp runtime_workflow(entry) do
    workflow = WorkflowReporting.public(entry[:workflow])

    case entry[:verification] do
      %{occurrence_id: id, task_ref: ref, receipt: receipt} when is_map(workflow) ->
        receipt = public_verification_receipt(receipt || %{})

        verification = %{
          occurrence_id: id,
          status: if(is_reference(ref), do: "running", else: receipt["status"]),
          step: receipt["step"],
          reason: receipt["reason"],
          next_action: receipt["next_action"]
        }

        Map.put(workflow, :verification, verification)

      _ ->
        workflow
    end
  end

  defp verification_pending?(entry), do: is_reference(get_in(entry, [:verification, :task_ref]))

  defp verification_blocks_retry?(entry),
    do: entry[:verification_declined?] == true or get_in(entry, [:verification, :receipt, "status"]) in ~w(blocked interrupted)

  defp verification_in_time?(entry) do
    case entry[:verification] do
      %{task_ref: ref, deadline: deadline} when is_reference(ref) -> System.monotonic_time(:millisecond) < deadline
      _ -> false
    end
  end

  defp take_verification(state, ref) do
    {job, tasks} = Map.pop(state.verification_tasks, ref)

    if job do
      Process.cancel_timer(job.timer)
      Process.demonitor(ref, [:flush])
    end

    {job, %{state | verification_tasks: tasks}}
  end

  defp cancel_verification(state, issue_id) do
    with %{verification: %{task_ref: ref} = active} = entry when is_reference(ref) <- state.running[issue_id],
         {job, state} when is_map(job) <- take_verification(state, ref) do
      Process.exit(job.pid, :kill)
      GenServer.reply(job.from, {:error, :verification_interrupted})
      entry = %{entry | verification: %{active | task_ref: nil}}
      interrupt_verification(state, entry)
    else
      _ -> state
    end
  end

  defp interrupt_verification(state, entry), do: record_verification(state, entry, verification_problem(:verification_interrupted), false)

  defp acknowledge_owner_report(state, entry, {:ok, operator, reply} = result) do
    request_id = reply["request_id"]
    receipt_id = reply["receipt_id"]

    case get_in(operator, [:owner_requests, entry.issue.id]) do
      %{
        "phase" => "acknowledged",
        "purpose" => "automatic_verification",
        "recipient" => %{"attempt_id" => attempt},
        "question" => %{"id" => ^request_id},
        "receipt" => %{"id" => ^receipt_id, "answer" => "2"}
      }
      when attempt == entry.attempt_id ->
        hold_verification(state, entry, operator, reply)

      _ ->
        persist_owner_transition(state, entry, result, {"Owner reply acknowledged", ""})
    end
  end

  defp acknowledge_owner_report(state, entry, error),
    do: persist_owner_transition(state, entry, error, {"Owner reply acknowledged", ""})

  defp hold_verification(state, entry, operator, reply) do
    occurrence = reply["occurrence_id"]
    reply = Map.put(reply, "verification", %{"status" => "blocked", "occurrence_id" => occurrence})

    if entry[:verification_declined?] do
      {:reply, {:ok, reply}, state}
    else
      save_verification_hold(state, entry, operator, occurrence, reply)
    end
  end

  defp save_verification_hold(state, entry, operator, occurrence, reply) do
    id = entry.issue.id
    hold = %{"identifier" => entry.identifier, "reason" => "awaiting_review", "review_state" => nil, "held_at" => DateTime.utc_now() |> DateTime.to_iso8601()}

    with :ok <- verification_scope(entry, attempt_project(entry)),
         {:ok, workflow, checkpoint} <- held_verification_workflow(entry, occurrence),
         {:ok, state} <- save_owner_operator(state, put_in(operator.holds[id], hold), id) do
      entry = Map.put(entry, :verification_declined?, true)
      entry = if entry.workflow.current_occurrence_id == occurrence, do: Map.delete(entry, :verification), else: entry
      entry = observe_public_report(entry, workflow, checkpoint)
      log_owner_activity(:acknowledged, OperatorRequest.view(state.operator)[id])
      {:reply, {:ok, reply}, put_running_entry(state, id, entry)}
    else
      {:error, reason, state} -> {:reply, {:error, reason}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp held_verification_workflow(%{verification: %{occurrence_id: occurrence, receipt: %{"status" => "blocked"} = receipt}} = entry, occurrence) do
    args = %{"type" => "stage_finish", "occurrence_id" => occurrence, "outcome" => "blocked"}

    case report_workflow(entry, host_stage_args(args, receipt)) do
      {:ok, workflow, _result, checkpoint} -> {:ok, workflow, checkpoint}
      {:error, _} = error -> error
    end
  end

  defp held_verification_workflow(entry, occurrence),
    do: {:ok, entry.workflow, {"Automatic verification held by owner", "Occurrence #{occurrence}"}}

  defp persist_owner_transition(state, entry, {:ok, operator, reply}, observation) do
    changed? = operator != state.operator

    case save_owner_operator(state, operator, entry.issue.id) do
      {:ok, state} ->
        entry = if changed?, do: observe_public_report(entry, entry.workflow, observation), else: entry
        if changed? and observation, do: log_owner_activity(:acknowledged, OperatorRequest.view(state.operator)[entry.issue.id])
        {:reply, {:ok, reply}, put_running_entry(state, entry.issue.id, entry)}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp persist_owner_transition(state, _entry, {:error, _} = error, _observation), do: {:reply, error, state}

  defp observe_public_report(entry, workflow, nil), do: %{entry | workflow: workflow}

  defp observe_public_report(entry, workflow, observation) do
    at = DateTime.utc_now()
    ProjectMetrics.activity(entry.attempt_id, at)
    RunHistory.record_workflow(entry.attempt_id, WorkflowReporting.public(workflow), observation)
    notify_dashboard()
    %{entry | workflow: workflow, last_codex_timestamp: at}
  end

  defp observe_thread_total(entry, %{"method" => "thread/tokenUsage/updated", "params" => params}, at) when is_map(params) do
    id = params["threadId"]

    if WorkflowReporting.known_thread?(entry.workflow, id) and
         (id != entry.binding["thread_id"] or params["turnId"] == entry.binding["turn_id"]) do
      case params["tokenUsage"] do
        %{"total" => total} when is_map(total) -> ProjectMetrics.observe(entry.attempt_id, id, :fresh, total, at)
        _ -> ProjectMetrics.gap(entry.attempt_id, at)
      end
    end
  end

  defp observe_thread_total(_entry, _notification, _at), do: :ok

  defp update_native_workflow(entry, %{agents: agents} = workflow, at) do
    previous = entry.workflow.agents
    new_ids = Map.keys(agents) -- Map.keys(previous)
    Enum.each(new_ids, &ProjectMetrics.bind_thread(entry.attempt_id, &1, :fresh, at))

    observation =
      case {agents == previous, new_ids} do
        {true, _} -> nil
        {false, []} -> {"Specialist status changed", ""}
        {false, _} -> {"Specialist thread confirmed", ""}
      end

    observe_public_report(entry, workflow, observation)
  end

  defp restore_owner_waits(operator, path) do
    operator
    |> Map.get(:owner_requests, %{})
    |> Enum.reduce_while({:ok, operator}, fn {issue_id, _}, {:ok, state} ->
      case OperatorRequest.hold(state, issue_id, "Runtime restarted before the worker acknowledged the reply") do
        {:ok, next, _request} -> {:cont, {:ok, next}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, ^operator} ->
        {operator, nil}

      {:ok, changed} ->
        case OperatorState.save(path, changed) do
          :ok -> {changed, nil}
          {:error, _} -> {%{changed | paused: true}, :owner_request_state_unavailable}
        end

      {:error, _} ->
        {%{operator | paused: true}, :owner_request_state_unavailable}
    end
  end

  defp owner_project_in_scope(:memory) do
    if OperatorScope.observation_id() == :memory, do: {:ok, :memory}, else: :unavailable
  end

  defp owner_project_in_scope(scope_id) do
    case OperatorScope.current() do
      {:ok, %{id: ^scope_id, profile_id: project}} -> {:ok, project}
      _ -> :unavailable
    end
  end

  defp authorize_owner_queue(params) do
    scope = params["expected_scope"]

    case ManagedProject.retry_authority() do
      :normal -> :ok
      :draining when is_binary(scope) -> :ok
      _ -> {:error, :managed_project_inactive}
    end
  end

  defp verify_owner_scope(%{"expected_scope" => scope_id, "address" => %{"project_id" => project}}) do
    case owner_project_in_scope(scope_id) do
      {:ok, :memory} -> :ok
      {:ok, ^project} when is_binary(project) -> :ok
      _ -> {:error, :scope_unavailable}
    end
  end

  defp verify_owner_scope(%{"expected_scope" => _}), do: {:error, :scope_unavailable}
  defp verify_owner_scope(_legacy_params), do: :ok

  defp owner_requests_in_scope(operator, :memory), do: OperatorRequest.view(operator)
  defp owner_requests_in_scope(_operator, nil), do: %{}

  defp owner_requests_in_scope(operator, project) do
    Map.filter(OperatorRequest.view(operator), fn {_id, request} -> request.address["project_id"] == project end)
  end

  defp recover_owner_wait(state, issue_id, reason) do
    with {:ok, operator, _request} <- OperatorRequest.hold(state.operator, issue_id, reason),
         {:ok, state} <- save_owner_operator(state, operator, issue_id) do
      state
    else
      {:error, _, state} -> state
      {:error, reason} -> pause_on_review_write_error(state, issue_id, reason)
    end
  end

  defp revoke_owner_dispatch(state, issue_id) do
    reason = "The queued request no longer matches the registered workflow"

    with {:ok, operator, _request} <- OperatorRequest.revoke_queue(state.operator, issue_id, reason),
         {:ok, state} <- save_owner_operator(state, operator, issue_id) do
      release_issue_claim(state, issue_id)
    else
      {:error, _, state} -> state
      {:error, error} -> pause_on_review_write_error(state, issue_id, error)
    end
  end

  defp consume_owner_dispatch(state, %{binding: binding}) do
    with {:ok, operator, handle} <- OperatorRequest.consume(state.operator, binding),
         {:ok, state} <- save_owner_operator(state, operator, binding["issue_id"]) do
      {:ok, state, is_binary(handle)}
    else
      {:error, _, state} -> {:error, :owner_state_write_failed, state}
      {:error, :stale_owner_hold} -> {:error, :owner_dispatch_stale}
      {:error, _} = error -> error
    end
  end

  defp save_owner_operator(%{operator: operator} = state, operator, _issue_id), do: {:ok, state}

  defp save_owner_operator(%{operator_state_error: error} = state, _operator, _issue_id) when not is_nil(error),
    do: {:error, :owner_request_state_unavailable, state}

  defp save_owner_operator(state, operator, issue_id) do
    case update_operator(state, operator) do
      {:reply, {:ok, _}, state} ->
        {:ok, state}

      {:reply, {:error, reason}, _} ->
        paused = pause_on_review_write_error(state, issue_id, reason)
        {:error, :owner_request_state_unavailable, paused}
    end
  end

  defp verify_reply_target(state, %{"issue_id" => issue_id} = address) do
    case get_in(state.operator, [:owner_requests, issue_id]) do
      %{"phase" => "live", "source" => source} ->
        case state.running[issue_id] do
          %{binding: ^source} -> :ok
          _ -> {:error, :stale_owner_request}
        end

      %{"source" => _} ->
        with {:ok, current} <- verify_queued_request(state, issue_id),
             true <- Enum.all?(~w(project_id issue_id identifier workspace workflow_id definition_id), &(address[&1] == current[&1])) do
          :ok
        else
          _ -> {:error, :stale_owner_request}
        end

      _ ->
        {:error, :stale_owner_request}
    end
  end

  defp verify_reply_target(_state, _address), do: {:error, :stale_owner_request}

  defp verify_queued_request(state, issue_id, require_routable? \\ false) do
    with %{"source" => %{"identifier" => identifier}} <- get_in(state.operator, [:owner_requests, issue_id]),
         {:ok, [%Issue{id: ^issue_id, identifier: ^identifier} = issue]} <- Tracker.fetch_issues_by_ids([issue_id]),
         true <- not require_routable? or candidate_issue?(issue, routing(Config.settings!().tracker)),
         {:ok, registration} <- Project.inspect_issue(issue),
         {:ok, %{config: config, prompt_template: prompt}} <- Workflow.current(),
         {:ok, definition} <- WorkflowReporting.definition(config["workflow_reporting"]) do
      registered = bound_definition_id(definition, prompt, Project.current(), owner_definition_hint(state, issue_id))
      {:ok, Map.merge(registration, %{"project_id" => current_project_id(), "definition_id" => registered})}
    else
      _ -> {:error, :stale_owner_hold}
    end
  end

  defp owner_request_view(state, request), do: OperatorRequest.view(state.operator)[request["source"]["issue_id"]]

  defp log_owner_activity(action, request) do
    Logger.info(
      "owner_request action=#{action} issue_id=#{request.issue_id} attempt_id=#{request.attempt_id}" <>
        " request_id=#{request.request_id} receipt_id=#{request.receipt.id}" <>
        " source=#{request.receipt.source} status=#{request.status}"
    )
  end

  defp deliver_owner_reply(state, %{"phase" => "live", "recipient" => recipient, "call" => call, "receipt" => receipt, "handle" => handle}) do
    case state.running[recipient["issue_id"]] do
      %{pid: pid, binding: binding} ->
        if Map.take(binding, Map.keys(recipient)) == recipient and binding["turn_id"] == call["turn_id"] do
          send(pid, {:symphony_owner_reply, binding["port_id"], binding["turn_id"], call["call_id"], %{"handle" => handle, "receipt" => receipt}})
        end

      _ ->
        :ok
    end
  end

  defp deliver_owner_reply(_state, _request), do: :ok

  defp public_operator(%{operator: operator} = state, scope) do
    holds = operator |> OperatorDecision.pending_holds(scope) |> Map.merge(OperatorState.holds(operator, scope))

    %{
      paused: OperatorState.paused?(operator, scope),
      instructions: OperatorState.instructions(operator, instruction_scope(state, scope)),
      holds: Map.new(holds, fn {id, hold} -> {id, Map.delete(hold, "delivery")} end)
    }
  end

  defp instruction_scope(%{hold_for_review: true}, _scope), do: :legacy
  defp instruction_scope(_state, scope) when is_binary(scope), do: scope
  defp instruction_scope(_state, nil), do: if(OperatorScope.observation_id() == :memory, do: :legacy)

  defp stop_selected_run(state, issue_id, entry, scope) do
    finished_at = DateTime.utc_now()

    if OperatorRequest.unresolved?(state.operator, issue_id),
      do: stop_owner_run(state, issue_id, entry, finished_at),
      else: stop_ordinary_run(state, issue_id, entry, scope, finished_at)
  end

  defp stop_owner_run(state, issue_id, entry, finished_at) do
    case OperatorRequest.hold(state.operator, issue_id, "Stopped by operator before the worker acknowledged the reply") do
      {:ok, operator, _request} ->
        update_operator(state, %{operator | paused: true}, fn saved ->
          finish_metrics(entry, :interrupted, finished_at)
          terminate_running_issue(saved, issue_id, false)
        end)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp stop_ordinary_run(state, issue_id, entry, scope, finished_at) do
    hold = %{
      "identifier" => entry.identifier,
      "reason" => "Stopped by operator",
      "stopped_at" => DateTime.to_iso8601(finished_at)
    }

    raw_scope = raw_control_scope(state, scope)
    operator = state.operator |> OperatorState.pause(raw_scope, true) |> OperatorState.stop(raw_scope, issue_id, hold)

    update_operator(state, operator, fn saved ->
      finish_metrics(entry, :interrupted, finished_at)
      saved = %{saved | review_reservations: Map.delete(saved.review_reservations, issue_id)}
      stop_and_block_issue(saved, issue_id, entry, "Stopped by operator; workspace preserved")
    end)
  end

  defp metrics_start(attempt, pid, at) do
    ProjectMetrics.start_attempt(%{id: attempt.id, project_id: attempt.binding["project_id"], issue_id: attempt.binding["issue_id"], worker_pid: pid}, at)
  end

  defp finish_metrics(entry, outcome, at \\ DateTime.utc_now())
  defp finish_metrics(%{terminal_outcome: _}, _outcome, _at), do: :ok
  defp finish_metrics(%{attempt_id: id}, outcome, at), do: ProjectMetrics.finish_attempt(id, outcome, at)
  defp finish_metrics(_entry, _outcome, _at), do: :ok

  defp worker_outcome(reason, entry) do
    cond do
      input_required_blocker?(entry) or verification_blocks_retry?(entry) or Map.get(entry, :ended_as) == :interrupted -> :interrupted
      reason == :normal -> :completed
      reason == :shutdown -> :interrupted
      true -> :failed
    end
  end

  defp exit_label({%RuntimeError{}, _}), do: :agent_run_failed
  defp exit_label(reason) when is_atom(reason), do: reason
  defp exit_label(_reason), do: :agent_exit

  defp integrate_runtime_info(state, issue_id, entry, info) do
    updated =
      entry
      |> maybe_put_runtime_value(:worker_host, info[:worker_host])
      |> maybe_put_runtime_value(:workspace_path, info[:workspace_path])

    notify_dashboard()
    put_running_entry(state, issue_id, updated)
  end

  defp update_in_scope?(%{binding: %{"port_id" => port, "thread_id" => root, "turn_id" => turn}} = entry, %{port_generation: port} = update) do
    thread = Map.get(update, :thread_id)
    event_turn = Map.get(update, :turn_id)
    compatible_legacy? = not Map.get(entry, :native_reporting?, false)

    (thread == root and (event_turn == turn or is_nil(event_turn))) or
      (is_nil(thread) and is_nil(event_turn) and (compatible_legacy? or update.event in [:notification, :other_message]))
  end

  defp update_in_scope?(%{workflow: nil}, %{event: :startup_failed}), do: true
  defp update_in_scope?(_entry, _update), do: false

  defp record_attempt_update(%{attempt_id: id, binding: %{"project_id" => project}}, update) do
    RunHistory.record(id, if(is_binary(project), do: safe_project_update(update), else: update))
  end

  defp safe_project_update(%{payload: %{"method" => method, "params" => params}} = update)
       when is_binary(method) and is_map(params) do
    item = params["item"]

    params =
      if is_map(item) and item["type"] in ~w(fileChange commandExecution mcpToolCall dynamicToolCall agentMessage) do
        %{"item" => Map.take(item, ~w(type phase status tool toolName exitCode))}
      else
        %{}
      end

    update |> Map.drop([:raw, :details, :reason]) |> Map.put(:payload, %{"method" => method, "params" => params})
  end

  defp safe_project_update(update), do: Map.drop(update, [:payload, :raw, :details, :reason])

  defp integrate_worker_update(state, issue_id, entry, update) do
    {updated, token_delta} = integrate_codex_update(entry, update)
    updated = if update.event == :turn_cancelled, do: Map.put(updated, :ended_as, :interrupted), else: updated

    updated =
      if is_binary(get_in(entry, [:binding, "project_id"])) do
        Map.put(updated, :last_codex_message, summarize_codex_update(safe_project_update(update)))
      else
        updated
      end

    notify_dashboard()

    state
    |> apply_codex_token_delta(token_delta)
    |> apply_codex_rate_limits(update)
    |> put_running_entry(issue_id, updated)
  end

  defp put_running_entry(state, issue_id, entry), do: %{state | running: Map.put(state.running, issue_id, entry)}

  defp admitted_operator_scope(state, params) do
    scope = decision_scope_id(state)
    if Map.get(params, "expected_scope", scope) == scope, do: {:ok, scope}, else: {:error, :scope_unavailable}
  end

  defp raw_control_scope(%{hold_for_review: true}, _scope), do: nil
  defp raw_control_scope(_state, scope), do: scope

  defp matching_started_run?({_id, entry}, identifier, started_at, scope) do
    timestamp = DateTime.to_iso8601(entry.started_at)
    entry.identifier == identifier and timestamp == started_at and matching_operator_scope?(entry, scope)
  end

  defp matching_operator_scope?(entry, scope) do
    case Map.get(entry, :scope_id, scope) do
      :memory -> scope == nil and Config.settings!().tracker.kind == "memory"
      admitted -> admitted == scope
    end
  end

  defp release_operator_hold(state, issue_id, request, scope) do
    hold = OperatorState.hold(state.operator, scope, issue_id)

    if hold["delivery"] && hold["delivery"]["phase"] != "blocked" do
      {:reply, {:error, :delivery_in_progress}, state}
    else
      release_saved_hold(state, issue_id, hold, request, scope)
    end
  end

  defp release_saved_hold(state, issue_id, hold, request, scope) do
    case {hold, request} do
      {%{"reason" => "awaiting_owner_reply"}, _} ->
        {:reply, {:error, :owner_request_held}, state}

      {%{"reason" => "Stopped by operator", "stopped_at" => token}, %{"reason" => "Stopped by operator", "held_at" => token}}
      when state.hold_for_review and is_binary(token) ->
        release_review(state, issue_id, Map.get(request, "instruction", ""), scope, request)

      {%{"reason" => "Stopped by operator"}, _} when state.hold_for_review ->
        {:reply, {:error, :stale_review}, state}

      {%{"reason" => "awaiting_review", "held_at" => token}, %{"reason" => "awaiting_review", "held_at" => token}} when is_binary(token) ->
        release_review(state, issue_id, Map.get(request, "instruction", ""), scope, request)

      {%{"reason" => "awaiting_review"}, _} ->
        {:reply, {:error, :stale_review}, state}

      {_, %{"reason" => reason}} when reason in ["awaiting_review", "Stopped by operator"] ->
        {:reply, {:error, :stale_review}, state}

      _ ->
        release_hold(state, issue_id, state.operator, scope)
    end
  end

  defp release_review(state, issue_id, text, scope, request \\ %{})

  defp release_review(state, issue_id, text, scope, request) when is_binary(text) and byte_size(text) <= 8_000 do
    operator =
      case String.trim(text) do
        "" -> state.operator
        note -> OperatorState.instruct(state.operator, raw_control_scope(state, scope), issue_id, note)
      end

    hold = OperatorState.hold(operator, scope, issue_id)

    if WorkflowCoordinator.enabled?(Project.current()) and hold do
      queue_review_resume(state, operator, issue_id, hold, request)
    else
      release_hold(state, issue_id, operator, scope)
    end
  end

  defp release_review(state, _issue_id, _invalid, _scope, _request), do: {:reply, {:error, :invalid_instruction}, state}

  defp queue_review_resume(state, operator, issue_id, hold, %{"resume_state" => board_state, "resume_revision" => revision})
       when is_binary(board_state) and is_binary(revision) do
    queued = %{
      "identifier" => hold["identifier"],
      "reason" => "resume_queued",
      "state" => board_state,
      "revision" => revision,
      "detail" => "This issue is queued to resume."
    }

    update_operator(state, OperatorState.stop(operator, nil, issue_id, queued), &release_issue_claim(&1, issue_id))
  end

  defp queue_review_resume(state, _operator, _issue_id, _hold, _request), do: {:reply, {:error, :stale_review}, state}

  defp release_hold(state, issue_id, operator, scope) do
    update_operator(state, OperatorState.release(operator, scope, issue_id), &release_issue_claim(&1, issue_id))
  end

  defp update_operator(state, operator, after_save \\ &Function.identity/1) do
    protected = %{operations: MapSet.new(state.decision_leases, fn {_id, lease} -> lease[:operation_id] end), issues: MapSet.new(Map.keys(state.running))}
    operator = OperatorState.compact(operator, protected)

    case persist_operator(state, operator) do
      :ok ->
        if state.operator[:owner_requests] != operator[:owner_requests], do: OperatorTelegram.owner_requests_changed()
        updated = after_save.(%{state | operator: operator, queue_review_generation: state.queue_review_generation + 1})
        notify_dashboard()
        {:reply, {:ok, public_operator(updated, decision_scope_id(updated))}, updated}

      {:error, reason} ->
        {:reply, {:error, {:operator_state_write_failed, reason}}, state}
    end
  end

  defp persist_operator(%State{hold_for_review: true, operator_state_path: nil}, _operator), do: {:error, :missing_operator_state_path}

  defp persist_operator(state, operator) do
    OperatorState.save(state.operator_state_path, %{operator | holds: Map.merge(state.review_reservations, operator.holds)})
  end

  defp maybe_review_backlog(state, issues, scope_id) do
    if scope_id == OperatorScope.observation_id() and backlog_review_idle?(state) and state.queue_review_task == nil and
         BacklogReview.due?(state.queue_review) and no_dispatchable_queue?(issues, state) do
      start_backlog_review(state, scope_id)
    else
      state
    end
  end

  defp start_backlog_review(state, scope_id) do
    now = DateTime.utc_now()
    config = Config.settings!()
    rules? = WorkflowCoordinator.enabled?(config.project)
    cooldown = if rules?, do: state.poll_interval_ms, else: config.agent.backlog_review_cooldown_ms

    info = %{
      state.queue_review
      | status: "reviewing",
        message: if(rules?, do: "Checking the Backlog against the project selection rules.", else: "PM and Staff are checking the backlog for ready work."),
        selected: nil,
        started_at: DateTime.to_iso8601(now),
        finished_at: nil,
        next_review_at: now |> DateTime.add(cooldown, :millisecond) |> DateTime.to_iso8601()
    }

    case BacklogReview.save(state.backlog_review_path, info) do
      :ok ->
        operator =
          review_operator(state)
          |> Map.put(:rules_only, rules?)
          |> Map.put(:queue_review_digest, state.queue_review.digest)
          |> Map.put(:review_recipient, self())

        task = Task.Supervisor.async_nolink(state.task_supervisor, fn -> state.backlog_review_fun.(operator) end)
        timer = Process.send_after(self(), {:backlog_review_timeout, task.ref}, 600_000)

        review = %{task: task, timer: timer, generation: state.queue_review_generation, scope_id: scope_id}
        %{state | queue_review: info, queue_review_task: review}

      {:error, _} ->
        %{
          state
          | queue_review: %{
              info
              | status: "error",
                message: "Backlog review could not save its checkpoint. No review was started."
            }
        }
    end
  end

  defp no_dispatchable_queue?(issues, state) do
    config = Config.settings!()

    WorkflowCoordinator.enabled?(config.project) or
      Enum.all?(issues, fn issue ->
        normalize_issue_state(issue.state) not in ["in progress", "in review"] and
          !should_dispatch_issue?(issue, state, config, decision_scope_id(state))
      end)
  end

  defp backlog_review_idle?(state) do
    config = Config.settings!()

    backlog_review_allowed?(config) and !intake_paused?(state) and state.operator_state_error == nil and
      map_size(state.running) == 0 and map_size(state.retry_attempts) == 0 and
      (not WorkflowCoordinator.enabled?(config.project) or native_queue_idle?(state))
  end

  defp backlog_review_allowed?(config) do
    ManagedProject.admitted?() and BacklogReview.promotion_setting(config) == :enabled and
      config.tracker.kind == "linear" and "Todo" in config.tracker.active_states
  end

  defp authorize_intake(:pause), do: :ok
  defp authorize_intake(:continue_intake), do: ManagedProject.authorize()

  defp ready_to_release?(state, scope) do
    tasks = ~w(running retry_attempts blocked verification_tasks review_reservations decision_leases)a

    is_nil(state.operator_state_error) and intake_paused?(state, scope) and
      is_nil(state.queue_review_task) and is_nil(state.delivery_task) and MapSet.size(state.claimed) == 0 and
      Enum.all?(tasks, &(map_size(Map.fetch!(state, &1)) == 0)) and
      Enum.all?(public_operator(state, scope).holds, fn {_id, hold} -> settled?(hold) end)
  end

  defp settled?(%{"reason" => "delivered"}), do: true
  defp settled?(%{"reason" => "awaiting_review", "review_state" => review}), do: is_binary(review)
  defp settled?(_), do: false

  defp release_activity(%{delivery_task: %{id: id}}), do: %{issue_id: id, phase: "Finishing publication"}
  defp release_activity(%{queue_review_task: task}) when not is_nil(task), do: %{issue_id: nil, phase: "Checking Backlog"}

  defp release_activity(state) do
    Enum.find_value(
      [{state.decision_leases, "Saving an operator decision"}, {state.review_reservations, "Finishing assignment"}],
      fn {jobs, phase} ->
        if map_size(jobs) > 0, do: %{issue_id: jobs |> Map.keys() |> Enum.min(), phase: phase}
      end
    )
  end

  defp native_queue_idle?(state) do
    case capture_admission() do
      {:ok, admission} -> match?({:ok, :empty, _}, coordinator_selection(state, admission))
      _ -> false
    end
  end

  defp finish_backlog_review(state, %{generation: generation, scope_id: scope_id}, result) do
    if scope_id == OperatorScope.observation_id() and
         generation == state.queue_review_generation and backlog_review_idle?(state) do
      apply_backlog_review(state, result)
    else
      complete_backlog_review(state, "discarded", "Queue controls changed during review. No issue was moved.")
    end
  end

  defp apply_backlog_review(state, {:ok, %{decision: "none", reason: reason} = result}) do
    state = %{state | queue_review: %{state.queue_review | digest: Map.get(result, :digest, state.queue_review.digest)}}
    complete_backlog_review(state, "no_match", reason)
  end

  defp apply_backlog_review(state, {:ok, %{decision: "nominate"} = nomination}) do
    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        state.backlog_promote_fun.(nomination, review_operator(state))
      end)

    result =
      case Task.yield(task, 4_000) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        _ -> {:error, :promotion_confirmation_failed}
      end

    case result do
      {:ok, identifier} ->
        state =
          complete_backlog_review(
            state,
            "promoted",
            "#{identifier} is ready in Todo. Delivery will start on the next queue check.",
            identifier
          )

        schedule_tick(state, 0)

      {:error, :promoted_decision_comment_failed} ->
        state
        |> pause_uncertain_promotion()
        |> complete_backlog_review(
          "error",
          "The issue moved to Todo, but its decision comment could not be saved. Intake is paused; check Linear.",
          nomination.identifier
        )

      {:error, :promotion_confirmation_failed} ->
        state
        |> pause_uncertain_promotion()
        |> complete_backlog_review(
          "error",
          "The Todo update could not be confirmed. Intake is paused; check Linear before repeating it.",
          nomination.identifier
        )

      _ ->
        complete_backlog_review(state, "discarded", "The nominated issue or queue changed. No new issue was approved.")
    end
  end

  defp apply_backlog_review(state, _result) do
    complete_backlog_review(
      state,
      "error",
      "Backlog review could not confirm ready work. It will retry after the cooldown."
    )
  end

  defp pause_uncertain_promotion(state) do
    scope = raw_control_scope(state, decision_scope_id(state))
    operator = OperatorState.pause(state.operator, scope, true)

    error =
      case persist_operator(state, operator) do
        :ok -> state.operator_state_error
        {:error, reason} -> reason
      end

    %{
      state
      | operator: operator,
        operator_state_error: error,
        queue_review_generation: state.queue_review_generation + 1
    }
  end

  defp review_operator(state) do
    scope = decision_scope_id(state)
    operator = public_operator(state, scope)
    runtime_holds = Map.new(state.blocked, fn {id, _} -> {id, %{"reason" => "Runtime requires operator input"}} end)

    decision_holds =
      for {id, %{scope: ^scope}} <- state.decision_leases, into: %{} do
        {id, %{"reason" => "Owner decision is being recorded"}}
      end

    holds = runtime_holds |> Map.merge(decision_holds) |> Map.merge(operator.holds)
    %{operator | holds: holds}
  end

  defp close_review_port(%{port: port}) when is_port(port) do
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp close_review_port(_review), do: :ok

  defp complete_backlog_review(state, status, message, selected \\ nil) do
    info = %{
      state.queue_review
      | status: status,
        message: message,
        selected: selected,
        finished_at: DateTime.utc_now() |> DateTime.to_iso8601()
    }

    case BacklogReview.save(state.backlog_review_path, info) do
      :ok ->
        %{state | queue_review: info}

      {:error, _} ->
        %{
          state
          | queue_review: %{
              info
              | status: "error",
                message: "Backlog review result could not be saved. Check the private runtime directory."
            }
        }
    end
  end

  defp backlog_review_snapshot(state) do
    config = Config.settings!()

    case BacklogReview.promotion_setting(config) do
      :enabled -> state.queue_review || BacklogReview.initial()
      :disabled -> %{BacklogReview.initial() | status: "disabled", message: "Automatic Backlog review is disabled."}
      :invalid_settings -> %{BacklogReview.initial() | status: "error", message: "Backlog promotion is off. Check the product intake settings in the primary checkout."}
    end
    |> Map.drop([:digest])
  end

  defp blocked_issue_state(%{issue: %Issue{state: state}}), do: state
  defp blocked_issue_state(_metadata), do: nil

  defp blocked_issue_url(%{issue: %Issue{url: url}}), do: url
  defp blocked_issue_url(_metadata), do: nil

  defp integrate_codex_update(running_entry, %{event: event, timestamp: timestamp} = update) do
    token_delta = extract_token_delta(running_entry, update)
    codex_input_tokens = Map.get(running_entry, :codex_input_tokens, 0)
    codex_output_tokens = Map.get(running_entry, :codex_output_tokens, 0)
    codex_total_tokens = Map.get(running_entry, :codex_total_tokens, 0)
    codex_app_server_pid = Map.get(running_entry, :codex_app_server_pid)
    last_reported_input = Map.get(running_entry, :codex_last_reported_input_tokens, 0)
    last_reported_output = Map.get(running_entry, :codex_last_reported_output_tokens, 0)
    last_reported_total = Map.get(running_entry, :codex_last_reported_total_tokens, 0)
    turn_count = Map.get(running_entry, :turn_count, 0)

    {
      Map.merge(running_entry, %{
        last_codex_timestamp: timestamp,
        last_codex_message: summarize_codex_update(update),
        session_id: session_id_for_update(running_entry.session_id, update),
        last_codex_event: event,
        codex_app_server_pid: codex_app_server_pid_for_update(codex_app_server_pid, update),
        codex_input_tokens: codex_input_tokens + token_delta.input_tokens,
        codex_output_tokens: codex_output_tokens + token_delta.output_tokens,
        codex_total_tokens: codex_total_tokens + token_delta.total_tokens,
        codex_last_reported_input_tokens: max(last_reported_input, token_delta.input_reported),
        codex_last_reported_output_tokens: max(last_reported_output, token_delta.output_reported),
        codex_last_reported_total_tokens: max(last_reported_total, token_delta.total_reported),
        turn_count: turn_count_for_update(turn_count, running_entry.session_id, update)
      }),
      token_delta
    }
  end

  defp codex_app_server_pid_for_update(_existing, %{codex_app_server_pid: pid})
       when is_binary(pid),
       do: pid

  defp codex_app_server_pid_for_update(_existing, %{codex_app_server_pid: pid})
       when is_integer(pid),
       do: Integer.to_string(pid)

  defp codex_app_server_pid_for_update(_existing, %{codex_app_server_pid: pid}) when is_list(pid),
    do: to_string(pid)

  defp codex_app_server_pid_for_update(existing, _update), do: existing

  defp session_id_for_update(_existing, %{session_id: session_id}) when is_binary(session_id),
    do: session_id

  defp session_id_for_update(existing, _update), do: existing

  defp turn_count_for_update(existing_count, existing_session_id, %{
         event: :session_started,
         session_id: session_id
       })
       when is_integer(existing_count) and is_binary(session_id) do
    if session_id == existing_session_id do
      existing_count
    else
      existing_count + 1
    end
  end

  defp turn_count_for_update(existing_count, _existing_session_id, _update)
       when is_integer(existing_count),
       do: existing_count

  defp turn_count_for_update(_existing_count, _existing_session_id, _update), do: 0

  defp summarize_codex_update(update) do
    %{
      event: update[:event],
      message: update[:payload] || update[:raw],
      timestamp: update[:timestamp]
    }
  end

  defp schedule_tick(%State{} = state, delay_ms) when is_integer(delay_ms) and delay_ms >= 0 do
    if is_reference(state.tick_timer_ref) do
      Process.cancel_timer(state.tick_timer_ref)
    end

    tick_token = make_ref()
    timer_ref = Process.send_after(self(), {:tick, tick_token}, delay_ms)

    %{
      state
      | tick_timer_ref: timer_ref,
        tick_token: tick_token,
        next_poll_due_at_ms: System.monotonic_time(:millisecond) + delay_ms
    }
  end

  defp schedule_poll_cycle_start do
    :timer.send_after(@poll_transition_render_delay_ms, self(), :run_poll_cycle)
    :ok
  end

  defp next_poll_in_ms(nil, _now_ms), do: nil

  defp next_poll_in_ms(next_poll_due_at_ms, now_ms) when is_integer(next_poll_due_at_ms) do
    max(0, next_poll_due_at_ms - now_ms)
  end

  defp pop_running_entry(state, issue_id) do
    {Map.get(state.running, issue_id), %{state | running: Map.delete(state.running, issue_id)}}
  end

  defp record_session_completion_totals(state, running_entry) when is_map(running_entry) do
    runtime_seconds = running_seconds(running_entry.started_at, DateTime.utc_now())

    codex_totals =
      apply_token_delta(
        state.codex_totals,
        %{
          input_tokens: 0,
          output_tokens: 0,
          total_tokens: 0,
          seconds_running: runtime_seconds
        }
      )

    %{state | codex_totals: codex_totals}
  end

  defp record_session_completion_totals(state, _running_entry), do: state

  defp refresh_runtime_config(%State{} = state) do
    config = Config.settings!()

    %{
      state
      | poll_interval_ms: config.polling.interval_ms,
        max_concurrent_agents: config.agent.max_concurrent_agents
    }
  end

  defp dispatch_slots_available?(%Issue{} = issue, %State{} = state, agent) do
    available_slots(state, agent) > 0 and state_slots_available?(issue, state.running, agent)
  end

  defp apply_codex_token_delta(
         %{codex_totals: codex_totals} = state,
         %{input_tokens: input, output_tokens: output, total_tokens: total} = token_delta
       )
       when is_integer(input) and is_integer(output) and is_integer(total) do
    %{state | codex_totals: apply_token_delta(codex_totals, token_delta)}
  end

  defp apply_codex_token_delta(state, _token_delta), do: state

  defp apply_codex_rate_limits(%State{} = state, update) when is_map(update) do
    case extract_rate_limits(update) do
      %{} = rate_limits ->
        %{state | codex_rate_limits: rate_limits}

      _ ->
        state
    end
  end

  defp apply_codex_rate_limits(state, _update), do: state

  defp apply_token_delta(codex_totals, token_delta) do
    input_tokens = Map.get(codex_totals, :input_tokens, 0) + token_delta.input_tokens
    output_tokens = Map.get(codex_totals, :output_tokens, 0) + token_delta.output_tokens
    total_tokens = Map.get(codex_totals, :total_tokens, 0) + token_delta.total_tokens

    seconds_running =
      Map.get(codex_totals, :seconds_running, 0) + Map.get(token_delta, :seconds_running, 0)

    %{
      input_tokens: max(0, input_tokens),
      output_tokens: max(0, output_tokens),
      total_tokens: max(0, total_tokens),
      seconds_running: max(0, seconds_running)
    }
  end

  defp extract_token_delta(running_entry, %{event: _, timestamp: _} = update) do
    running_entry = running_entry || %{}
    usage = extract_token_usage(update)

    {
      compute_token_delta(
        running_entry,
        :input,
        usage,
        :codex_last_reported_input_tokens
      ),
      compute_token_delta(
        running_entry,
        :output,
        usage,
        :codex_last_reported_output_tokens
      ),
      compute_token_delta(
        running_entry,
        :total,
        usage,
        :codex_last_reported_total_tokens
      )
    }
    |> Tuple.to_list()
    |> then(fn [input, output, total] ->
      %{
        input_tokens: input.delta,
        output_tokens: output.delta,
        total_tokens: total.delta,
        input_reported: input.reported,
        output_reported: output.reported,
        total_reported: total.reported
      }
    end)
  end

  defp compute_token_delta(running_entry, token_key, usage, reported_key) do
    next_total = get_token_usage(usage, token_key)
    prev_reported = Map.get(running_entry, reported_key, 0)

    delta =
      if is_integer(next_total) and next_total >= prev_reported do
        next_total - prev_reported
      else
        0
      end

    %{
      delta: max(delta, 0),
      reported: if(is_integer(next_total), do: next_total, else: prev_reported)
    }
  end

  defp extract_token_usage(update) do
    payloads = [
      update[:usage],
      Map.get(update, "usage"),
      Map.get(update, :usage),
      update[:payload],
      Map.get(update, "payload"),
      update
    ]

    Enum.find_value(payloads, &absolute_token_usage_from_payload/1) ||
      Enum.find_value(payloads, &turn_completed_usage_from_payload/1) ||
      %{}
  end

  defp extract_rate_limits(update) do
    rate_limits_from_payload(update[:rate_limits]) ||
      rate_limits_from_payload(Map.get(update, "rate_limits")) ||
      rate_limits_from_payload(Map.get(update, :rate_limits)) ||
      rate_limits_from_payload(update[:payload]) ||
      rate_limits_from_payload(Map.get(update, "payload")) ||
      rate_limits_from_payload(update)
  end

  defp absolute_token_usage_from_payload(payload) when is_map(payload) do
    absolute_paths = [
      ["params", "msg", "payload", "info", "total_token_usage"],
      [:params, :msg, :payload, :info, :total_token_usage],
      ["params", "msg", "info", "total_token_usage"],
      [:params, :msg, :info, :total_token_usage],
      ["params", "tokenUsage", "total"],
      [:params, :tokenUsage, :total],
      ["tokenUsage", "total"],
      [:tokenUsage, :total]
    ]

    explicit_map_at_paths(payload, absolute_paths)
  end

  defp absolute_token_usage_from_payload(_payload), do: nil

  defp turn_completed_usage_from_payload(payload) when is_map(payload) do
    method = Map.get(payload, "method") || Map.get(payload, :method)

    if method in ["turn/completed", :turn_completed] do
      direct =
        Map.get(payload, "usage") ||
          Map.get(payload, :usage) ||
          map_at_path(payload, ["params", "usage"]) ||
          map_at_path(payload, [:params, :usage])

      if is_map(direct) and integer_token_map?(direct), do: direct
    end
  end

  defp turn_completed_usage_from_payload(_payload), do: nil

  defp rate_limits_from_payload(payload) when is_map(payload) do
    direct = Map.get(payload, "rate_limits") || Map.get(payload, :rate_limits)

    cond do
      rate_limits_map?(direct) ->
        direct

      rate_limits_map?(payload) ->
        payload

      true ->
        rate_limit_payloads(payload)
    end
  end

  defp rate_limits_from_payload(payload) when is_list(payload) do
    rate_limit_payloads(payload)
  end

  defp rate_limits_from_payload(_payload), do: nil

  defp rate_limit_payloads(payload) when is_map(payload) do
    Map.values(payload)
    |> Enum.reduce_while(nil, fn
      value, nil ->
        case rate_limits_from_payload(value) do
          nil -> {:cont, nil}
          rate_limits -> {:halt, rate_limits}
        end

      _value, result ->
        {:halt, result}
    end)
  end

  defp rate_limit_payloads(payload) when is_list(payload) do
    payload
    |> Enum.reduce_while(nil, fn
      value, nil ->
        case rate_limits_from_payload(value) do
          nil -> {:cont, nil}
          rate_limits -> {:halt, rate_limits}
        end

      _value, result ->
        {:halt, result}
    end)
  end

  defp rate_limits_map?(payload) when is_map(payload) do
    limit_id =
      Map.get(payload, "limit_id") ||
        Map.get(payload, :limit_id) ||
        Map.get(payload, "limit_name") ||
        Map.get(payload, :limit_name)

    has_buckets =
      Enum.any?(
        ["primary", :primary, "secondary", :secondary, "credits", :credits],
        &Map.has_key?(payload, &1)
      )

    !is_nil(limit_id) and has_buckets
  end

  defp rate_limits_map?(_payload), do: false

  defp explicit_map_at_paths(payload, paths) when is_map(payload) and is_list(paths) do
    Enum.find_value(paths, fn path ->
      value = map_at_path(payload, path)

      if is_map(value) and integer_token_map?(value), do: value
    end)
  end

  defp explicit_map_at_paths(_payload, _paths), do: nil

  defp map_at_path(payload, path) when is_map(payload) and is_list(path) do
    Enum.reduce_while(path, payload, fn key, acc ->
      if is_map(acc) and Map.has_key?(acc, key) do
        {:cont, Map.get(acc, key)}
      else
        {:halt, nil}
      end
    end)
  end

  defp map_at_path(_payload, _path), do: nil

  defp integer_token_map?(payload) do
    token_fields = [
      :input_tokens,
      :output_tokens,
      :total_tokens,
      :prompt_tokens,
      :completion_tokens,
      :inputTokens,
      :outputTokens,
      :totalTokens,
      :promptTokens,
      :completionTokens,
      "input_tokens",
      "output_tokens",
      "total_tokens",
      "prompt_tokens",
      "completion_tokens",
      "inputTokens",
      "outputTokens",
      "totalTokens",
      "promptTokens",
      "completionTokens"
    ]

    token_fields
    |> Enum.any?(fn field ->
      value = payload_get(payload, field)
      !is_nil(integer_like(value))
    end)
  end

  defp get_token_usage(usage, :input),
    do:
      payload_get(usage, [
        "input_tokens",
        "prompt_tokens",
        :input_tokens,
        :prompt_tokens,
        :input,
        "promptTokens",
        :promptTokens,
        "inputTokens",
        :inputTokens
      ])

  defp get_token_usage(usage, :output),
    do:
      payload_get(usage, [
        "output_tokens",
        "completion_tokens",
        :output_tokens,
        :completion_tokens,
        :output,
        :completion,
        "outputTokens",
        :outputTokens,
        "completionTokens",
        :completionTokens
      ])

  defp get_token_usage(usage, :total),
    do:
      payload_get(usage, [
        "total_tokens",
        "total",
        :total_tokens,
        :total,
        "totalTokens",
        :totalTokens
      ])

  defp payload_get(payload, fields) when is_list(fields) do
    Enum.find_value(fields, fn field -> map_integer_value(payload, field) end)
  end

  defp payload_get(payload, field), do: map_integer_value(payload, field)

  defp map_integer_value(payload, field) do
    if is_map(payload) do
      value = Map.get(payload, field)
      integer_like(value)
    else
      nil
    end
  end

  defp running_seconds(%DateTime{} = started_at, %DateTime{} = now) do
    max(0, DateTime.diff(now, started_at, :second))
  end

  defp running_seconds(_started_at, _now), do: 0

  defp integer_like(value) when is_integer(value) and value >= 0, do: value

  defp integer_like(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {num, _} when num >= 0 -> num
      _ -> nil
    end
  end

  defp integer_like(_value), do: nil
end
