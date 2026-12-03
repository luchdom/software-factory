defmodule SymphonyElixirWeb.FactoryLive do
  @moduledoc """
  Session workflow, issue board, analytics and operator settings over the local runtime.
  """

  use Phoenix.LiveView, layout: false, log: false

  import SymphonyElixirWeb.FactoryComponents

  alias SymphonyElixir.{BoardQueue, Config, ExternalProjectControl, ManagedProject}
  alias SymphonyElixir.{OperatorBoard, OperatorDecision}
  alias SymphonyElixir.{OperatorOperations, OperatorScope, OperatorTelegram}
  alias SymphonyElixir.{Orchestrator, Project, ProjectMetrics, ProjectWorkflowSettings, RunHistory, WorkflowReporting}
  alias SymphonyElixirWeb.{Endpoint, FactoryAnalytics, FactoryBoard, FactoryEvents, FactoryRequests}
  alias SymphonyElixirWeb.{FactorySettings, FactoryWorkflow, ObservabilityPubSub, Presenter}

  @views %{
    workflow: {"overview", "Real-time workflow view"},
    board: {"board", "Issue board"},
    agents: {"agents", "Agent directory"},
    analytics: {"analytics", "Analytics"},
    events: {"events", "Event log"},
    settings: {"settings", "Settings"}
  }
  @empty_history %{runs: [], run_id: nil, kind: "all", events: [], more: false, truncated: false, error: nil}
  @empty_event_filters %{issue: nil, run: nil, search: "", kind: "", sort: "newest", layout: "auto"}
  @history_kinds ~w(lifecycle message command tool checkpoint error)
  @fallback_events %{
    "save_instruction" => :instruction,
    "issue_recovery" => :recover,
    "verify" => :verify,
    "stop" => :stop
  }
  @action_success %{
    pause: "Intake paused.",
    resume_intake: "Intake resumed.",
    resume_run: "The held run resumed. Intake stays paused.",
    stop: "Run stopped. Intake paused and this issue is held.",
    instruction: "Instruction saved for this issue's next turn.",
    verify: "Host E2E check started. The completed receipt will appear in verification output.",
    requeue_hold: "Next run queued for the registered worktree.",
    return_to_todo: "Issue moved to Todo. Intake remains paused.",
    move_to_todo: "Moved to Todo in Linear.",
    telegram_setup: "Bot connected. Complete private pairing in Telegram.",
    telegram_renew: "Pairing link renewed. Open it in your private chat.",
    telegram_test: "Test question sent. Answer it in your paired private Telegram chat."
  }
  @action_failure %{
    telegram_setup: "Telegram could not verify this token. Check the dedicated bot and enter its token again.",
    telegram_renew: "Pairing could not be renewed. Check the bot connection.",
    telegram_test: "The test question could not be sent. Check the private pairing.",
    stop: "The run could not be stopped. Review the current attempt and runtime state.",
    verify: "The browser check did not start. Review intake, current runs and the verified workspace.",
    requeue_hold: "The recovery action was refused. Refresh the current checkpoint and workspace.",
    return_to_todo: "The recovery action was refused. Refresh the current checkpoint and workspace.",
    move_to_todo: "Refresh the board and review the issue before trying again."
  }
  @bound_forms ~w(
    request_draft save_answer queue_request check_answer recovery_draft issue_recovery
    inspect_changes inspect_artifact intake external_run ask_external_stop ask_stop stop verify save_instruction
    move_board_issue open_board_request
    telegram_setup telegram_renew telegram_test
  )
  @scope_queries ~w(issue run session session_issue agent stage trace request request_issue event cursor search milestone evidence)
  @snapshot_timeout_ms 1_000

  @impl true
  def mount(_params, _session, socket) do
    settings = Config.settings!()
    setup? = match?(%{"setup_required" => true}, settings.project)

    if !setup? && Presenter.legacy_raw_dashboard?(),
      do: {:ok, redirect(socket, to: "/legacy")},
      else: mount_factory(socket, settings, setup?)
  end

  defp mount_factory(socket, settings, setup?) do
    project = settings.project || %{}
    writable = controls_enabled?()
    workflow = ProjectWorkflowSettings.status(settings.project)

    if connected?(socket) do
      unless setup? do
        :ok = ObservabilityPubSub.subscribe()
        send(self(), :runtime_refresh)
      end

      Process.send_after(self(), :runtime_tick, 1_000)
    end

    socket =
      assign(socket,
        base: "/factory",
        params: %{view: "overview", query: %{}},
        project: project,
        project_name: project["name"] || "Symphony",
        managed_project: ManagedProject.managed?(),
        manager_origin: ManagedProject.settings_origin(),
        settings: settings,
        writable: writable,
        setup_required: setup?,
        catalogue: !setup? and settings.tracker.kind == "memory" and writable,
        workflow_view: workflow,
        workflow_form: workflow,
        workflow_token: workflow_token(workflow),
        workflow_feedback: %{},
        payload: nil,
        fresh: :loading,
        refresh_queued: false,
        now: DateTime.utc_now(),
        ticks: 0,
        board: nil,
        notice: nil,
        recent: [],
        run: nil,
        selected_run: nil,
        run_issue: nil,
        selected_stage: nil,
        selected_agent: nil,
        trace: "summary",
        agent_search: "",
        issue: nil,
        board_search: "",
        board_mode: "board",
        board_move_notice: nil,
        milestone: "",
        history: @empty_history,
        history_limit: 50,
        inspection: nil,
        confirm_stop: nil,
        external_confirm: nil,
        recovery_draft: nil,
        definition: false,
        action_notices: %{},
        jobs: MapSet.new(),
        metrics: nil,
        period: 7,
        event_page: nil,
        event_detail: nil,
        event_detail_unavailable: false,
        event_filters: @empty_event_filters,
        event_previous: %{},
        telegram: nil,
        requests: %{},
        legacy_operations: [],
        request_modal: nil,
        request_draft: %{},
        request_errors: %{},
        draft_scope: if(!setup?, do: effective_scope()),
        scope_epoch: 0,
        scope_notice: nil,
        native_requests_current: false,
        legacy_requests_current: false
      )

    {:ok, attach_hook(socket, :factory_browser_scope, :handle_event, &scope_event/3)}
  end

  @impl true
  def handle_params(params, uri, socket) do
    {view, title} = Map.fetch!(@views, socket.assigns.live_action)
    previous = socket.assigns.params
    base = if String.starts_with?(URI.parse(uri).path || "", "/factory"), do: "/factory", else: ""
    clean = view_params(view, params)

    socket =
      socket
      |> assign(base: base, external_confirm: nil, params: %{view: view, query: clean}, title: title, page_title: title)
      |> enter_workflow_settings(previous)

    if socket.assigns.setup_required,
      do: {:noreply, socket},
      else: handle_runtime_params(socket, view, clean, previous.view)
  end

  defp handle_runtime_params(socket, view, clean, previous_view) do
    socket = socket |> apply_params(view, clean, previous_view) |> align_request_modal(clean["request"])

    case observe_scope(socket) do
      {:changed, current} ->
        {:noreply, current}

      {:same, current} ->
        current = if connected?(current), do: current |> load_view() |> refresh_request_modal(), else: current
        {_status, current} = observe_scope(current)
        {:noreply, current}
    end
  end

  defp enter_workflow_settings(%{assigns: %{params: %{view: "settings"}}} = socket, previous) do
    if settings_tab(socket.assigns) == "workflow" and (previous.view != "settings" or previous.query["tab"] != "workflow") do
      workflow = ProjectWorkflowSettings.status(socket.assigns.settings.project)
      assign(socket, workflow_view: workflow, workflow_form: workflow, workflow_feedback: %{})
    else
      socket
    end
  end

  defp enter_workflow_settings(socket, _previous), do: socket

  defp apply_params(socket, view, params, previous) when view in ["overview", "agents"] do
    socket
    |> assign(
      selected_run: params["session"] || if(previous != view, do: socket.assigns.selected_run),
      run_issue: params["session_issue"] || if(previous != view, do: socket.assigns.run_issue),
      selected_stage: params["stage"],
      selected_agent: params["agent"],
      trace: params["trace"] || "summary",
      agent_search: params["search"] || ""
    )
    |> assign(definition: false)
  end

  defp apply_params(socket, "board", params, _previous) do
    socket
    |> assign(
      board_mode: params["mode"] || "board",
      milestone: params["milestone"] || "",
      board_search: params["search"] || ""
    )
  end

  defp apply_params(socket, "analytics", params, _previous),
    do: assign(socket, period: if(params["period"] == "14", do: 14, else: 7))

  defp apply_params(socket, "events", params, _previous) do
    assign(socket, :event_filters, %{
      issue: params["issue"],
      run: params["run"],
      search: params["search"] || "",
      kind: params["kind"] || "",
      sort: params["sort"] || "newest",
      layout: params["layout"] || "auto"
    })
  end

  defp apply_params(socket, _view, _params, _previous), do: socket

  @impl true
  def handle_info(:observability_updated, %{assigns: %{setup_required: true}} = socket), do: {:noreply, socket}

  def handle_info(:observability_updated, %{assigns: %{refresh_queued: true}} = socket), do: {:noreply, socket}

  def handle_info(:observability_updated, socket) do
    Process.send_after(self(), :runtime_refresh, 60)
    {:noreply, assign(socket, :refresh_queued, true)}
  end

  def handle_info(:runtime_refresh, %{assigns: %{setup_required: true}} = socket), do: {:noreply, refresh_workflow_view(socket)}
  def handle_info(:runtime_refresh, socket), do: {:noreply, refresh_data(socket)}

  def handle_info(:runtime_tick, socket) do
    Process.send_after(self(), :runtime_tick, 1_000)
    tick = socket.assigns.ticks + 1
    socket = assign(socket, now: DateTime.utc_now(), ticks: tick)

    socket =
      if rem(tick, 5) == 0 do
        socket = refresh_workflow_view(socket)
        if socket.assigns.setup_required || socket.assigns.refresh_queued, do: socket, else: refresh_data(socket)
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("select_run", %{"run" => key}, socket) do
    case Enum.find(active_runs(socket.assigns.payload), &(&1.key == key)) do
      nil -> {:noreply, socket}
      run -> {:noreply, patch(socket, %{"session" => run.key, "session_issue" => run.issue_identifier, "agent" => nil, "stage" => nil})}
    end
  end

  def handle_event("inspect_stage", %{"id" => id}, socket),
    do: {:noreply, patch(socket, %{"stage" => bounded(id), "agent" => nil, "trace" => nil})}

  def handle_event("inspect_agent", %{"id" => id}, socket),
    do: {:noreply, patch(socket, %{"agent" => bounded(id), "stage" => nil, "trace" => nil})}

  def handle_event("follow", _params, socket),
    do: {:noreply, patch(socket, %{"stage" => nil, "agent" => nil, "trace" => nil})}

  def handle_event("trace", %{"tab" => trace}, socket) when trace in ~w(summary activity plan),
    do: {:noreply, patch(socket, %{"trace" => trace})}

  def handle_event("agent_search", %{"search" => search}, socket),
    do: {:noreply, patch(socket, %{"search" => bounded(search)}, replace: true)}

  def handle_event("definition", _params, socket), do: {:noreply, assign(socket, :definition, true)}
  def handle_event("close_definition", _params, socket), do: {:noreply, assign(socket, :definition, false)}

  def handle_event("board_mode", %{"mode" => mode}, socket) when mode in ~w(attention all board),
    do: {:noreply, patch(socket, %{"mode" => mode})}

  def handle_event("board_milestone", %{"milestone" => id}, socket),
    do: {:noreply, patch(socket, %{"milestone" => bounded(id)})}

  def handle_event("board_search", %{"search" => search}, socket),
    do: {:noreply, patch(socket, %{"search" => bounded(search)}, replace: true)}

  def handle_event("open_issue", %{"issue" => identifier}, socket) do
    if board_issue(socket.assigns.board, identifier),
      do: {:noreply, patch(socket, %{"issue" => identifier, "evidence" => nil})},
      else: {:noreply, assign(socket, :notice, "This issue is unavailable in this project.")}
  end

  def handle_event("open_board_request", %{"issue" => identifier}, %{assigns: %{live_action: :board} = assigns} = socket) do
    item = board_issue(assigns.board, identifier)

    case board_request(assigns, item) do
      nil ->
        {:noreply, socket}

      request ->
        updated = assign(socket, :request_modal, request)
        {:noreply, patch(updated, %{"request_issue" => identifier, "request" => request.dom_id})}
    end
  end

  def handle_event("move_board_issue", %{"id" => id, "revision" => revision}, %{assigns: %{live_action: :board} = assigns} = socket) do
    items = (assigns.board || %{})[:issues] || []
    external = get_in(assigns.payload || %{}, [:external_control])

    if board_moves_enabled?(assigns, external) and Enum.any?(items, &(&1.id == id && &1.revision == revision)) do
      target = %{"issue_id" => id, "revision" => revision, "control_revision" => external && external.revision}
      mutate(assign(socket, :board_move_notice, nil), :move_to_todo, id, target)
    else
      {:noreply, assign(socket, :board_move_notice, "The issue or project changed. Refresh the board before moving it.")}
    end
  end

  def handle_event("close_issue", _params, socket),
    do: {:noreply, patch(socket, %{"issue" => nil, "evidence" => nil}, replace: true)}

  def handle_event("refresh_board", _params, socket) do
    :ok = OperatorBoard.refresh()
    {:noreply, assign(socket, :notice, "Refreshing project issues…")}
  end

  def handle_event("save_workflow_settings", params, socket) do
    {:noreply, save_workflow_settings(socket, params)}
  end

  def handle_event("history_run", %{"run" => run}, socket) do
    socket = assign(socket, history_limit: 50, history: %{socket.assigns.history | run_id: bounded(run)})
    {:noreply, load_board_history(socket)}
  end

  def handle_event("history_kind", %{"kind" => kind}, socket) when kind in ["all" | @history_kinds] do
    socket = assign(socket, history_limit: 50, history: %{socket.assigns.history | kind: kind})
    {:noreply, load_board_history(socket)}
  end

  def handle_event("history_older", _params, socket) do
    socket = update(socket, :history_limit, &min(1_000, &1 + 50))
    {:noreply, load_board_history(socket)}
  end

  def handle_event("inspect_changes", _params, %{assigns: %{issue: %{} = item}} = socket) do
    begin_action(socket, :changes, item.id, fn -> {:ok, OperatorBoard.changes(item)} end)
  end

  def handle_event("inspect_artifact", %{"name" => name}, %{assigns: %{issue: %{} = item}} = socket) do
    if name in item.artifacts do
      begin_action(socket, :artifact, item.id, fn -> read_artifact(item, name) end)
    else
      {:noreply, put_action_notice(socket, item.id, :artifact, "The artifact is unavailable.")}
    end
  end

  def handle_event("intake", %{"action" => action} = params, %{assigns: %{payload: %{intake_owner: "external"}}} = socket)
      when action in ["pause", "resume"], do: external_action(socket, action, params)

  def handle_event("ask_external_stop", params, socket) do
    if current_external_target?(socket, "stop", params) do
      {:noreply, assign(socket, :external_confirm, {params["run"], params["revision"]})}
    else
      {:noreply, put_action_notice(socket, nil, :stop, "The run changed. Review the current run before stopping it.")}
    end
  end

  def handle_event("cancel_external_stop", _params, socket), do: {:noreply, assign(socket, :external_confirm, nil)}

  def handle_event("external_run", %{"action" => action} = params, socket) when action in ["stop", "resume-run"],
    do: external_action(socket, action, params)

  def handle_event("intake", %{"action" => action}, socket) when action in ["pause", "resume"] do
    operation = if action == "pause", do: :pause, else: :resume_intake
    mutate(socket, operation, nil, %{})
  end

  def handle_event("ask_stop", %{"attempt" => attempt}, socket) do
    if writable?(socket) && exact_issue_run?(socket, attempt),
      do: {:noreply, assign(socket, :confirm_stop, attempt)},
      else: {:noreply, put_action_notice(socket, issue_id(socket), :stop, "The selected attempt is unavailable.")}
  end

  def handle_event("cancel_stop", _params, socket), do: {:noreply, assign(socket, :confirm_stop, nil)}

  def handle_event("stop", %{"attempt" => attempt}, %{assigns: %{issue: %{} = item, confirm_stop: attempt}} = socket) do
    socket = assign(socket, :confirm_stop, nil)

    if exact_issue_run?(socket, attempt),
      do: mutate(socket, :stop, item.id, %{"issue_id" => item.id, "attempt_id" => attempt}),
      else: {:noreply, put_action_notice(socket, item.id, :stop, "The attempt changed. Review the current run before stopping it.")}
  end

  def handle_event("verify", %{"issue_id" => id, "revision" => revision}, %{assigns: %{issue: %{id: id, revision: revision}}} = socket),
    do: mutate(socket, :verify, id, %{"issue_id" => id, "revision" => revision})

  def handle_event("save_instruction", %{"issue_id" => id, "text" => text}, %{assigns: %{issue: %{id: id}}} = socket),
    do: mutate(socket, :instruction, id, %{"issue_id" => id, "text" => text})

  def handle_event("recovery_draft", %{"issue_id" => id, "revision" => revision, "note" => note} = params, socket)
      when is_binary(note) and byte_size(note) <= 32_000 do
    key = {scope_token(socket.assigns), id, revision, params["hold_id"]}

    socket =
      if writable?(socket) && key == recovery_key(socket.assigns),
        do: assign(socket, :recovery_draft, {key, Map.take(params, ["note", "confirmed"])}),
        else: socket

    {:noreply, socket}
  end

  def handle_event("issue_recovery", %{"issue_id" => id, "revision" => revision, "confirmed" => "yes", "note" => note} = params, %{assigns: %{issue: %{id: id, revision: revision}}} = socket) do
    target = %{"issue_id" => id, "revision" => revision, "note" => note}
    target = if is_binary(params["hold_id"]), do: Map.put(target, "hold_id", params["hold_id"]), else: target
    mutate(socket, :recover, id, target)
  end

  def handle_event("telegram_setup", %{"token" => token}, socket) do
    scope = socket.assigns.draft_scope

    if writable?(socket),
      do: begin_action(socket, :telegram_setup, nil, fn -> OperatorTelegram.setup(OperatorTelegram, token, scope) end),
      else: {:noreply, socket}
  end

  def handle_event("telegram_renew", _params, socket) do
    scope = socket.assigns.draft_scope

    if writable?(socket) do
      begin_action(socket, :telegram_renew, nil, fn -> OperatorTelegram.renew_pairing(OperatorTelegram, scope) end)
    else
      {:noreply, socket}
    end
  end

  def handle_event("telegram_test", _params, socket) do
    scope = socket.assigns.draft_scope

    if writable?(socket) do
      begin_action(socket, :telegram_test, nil, fn -> OperatorTelegram.test_question(OperatorTelegram, scope) end)
    else
      {:noreply, socket}
    end
  end

  def handle_event("open_request", %{"id" => id}, socket) do
    candidates = current_request_candidates(socket)

    case Enum.find(candidates, &(&1.dom_id == id)) do
      nil ->
        {:noreply, socket}

      request ->
        changes = request_path_params(socket, id)
        {:noreply, socket |> assign(:request_modal, request) |> patch(changes)}
    end
  end

  def handle_event("close_request", _params, socket),
    do: {:noreply, patch(socket, %{"request" => nil, "request_issue" => nil}, replace: true)}

  def handle_event(
        "request_draft",
        %{"request" => id, "answer" => answer},
        %{assigns: %{request_modal: %{dom_id: id}}} = socket
      )
      when is_binary(answer) and byte_size(answer) <= 32_000 do
    request = current_request(socket)

    with %{answer_allowed: true} <- request,
         true <- writable?(socket) && request_fresh?(request, socket.assigns) do
      key = {scope_token(socket.assigns), id}
      {:noreply, assign(socket, :request_draft, %{key => %{"answer" => answer}})}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("save_answer", %{"request" => id, "fingerprint" => fingerprint, "answer" => answer}, %{assigns: %{request_modal: %{dom_id: id}}} = socket) do
    request_action(socket, :save_answer, fingerprint, answer)
  end

  def handle_event("queue_request", %{"fingerprint" => fingerprint}, socket),
    do: request_action(socket, :queue_request, fingerprint, nil)

  def handle_event("check_answer", %{"fingerprint" => fingerprint}, socket),
    do: request_action(socket, :check_answer, fingerprint, nil)

  def handle_event("select_period", %{"period" => period}, socket) when period in ["7", "14"],
    do: {:noreply, patch(socket, %{"period" => period})}

  def handle_event("event_layout", %{"layout" => layout}, socket) when layout in ["table", "list"],
    do: {:noreply, patch(socket, %{"layout" => layout})}

  def handle_event("event_filters", params, socket) do
    run = if socket.assigns.event_filters.issue == bounded(params["issue"]), do: socket.assigns.event_filters.run

    {:noreply,
     patch(
       socket,
       %{
         "issue" => bounded(params["issue"]),
         "run" => run,
         "kind" => bounded(params["kind"]),
         "search" => bounded(params["search"]),
         "sort" => mode(params["sort"], ["newest", "oldest"]),
         "cursor" => nil,
         "event" => nil
       },
       replace: true
     )}
  end

  def handle_event("events_next", _params, %{assigns: %{event_page: %{cursor: cursor}}} = socket) when is_binary(cursor) do
    previous = socket.assigns.params.query["cursor"]
    socket = update(socket, :event_previous, &Map.put(&1, cursor, previous))
    {:noreply, patch(socket, %{"cursor" => cursor})}
  end

  def handle_event("events_previous", _params, socket) do
    cursor = socket.assigns.params.query["cursor"]
    {:noreply, patch(socket, %{"cursor" => socket.assigns.event_previous[cursor]})}
  end

  def handle_event("open_event", %{"key" => key}, socket),
    do: {:noreply, patch(socket, %{"event" => bounded(key)})}

  def handle_event("close_event", _params, socket),
    do: {:noreply, patch(socket, %{"event" => nil}, replace: true)}

  def handle_event(event, _params, socket) when event in ~w(issue_recovery stop verify save_instruction) do
    reason = "The target changed or confirmation is incomplete. Review the saved issue and try again."
    {:noreply, put_action_notice(socket, issue_id(socket), Map.fetch!(@fallback_events, event), reason)}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp read_artifact(item, name) do
    case OperatorBoard.artifact(item, item.workpad, name) do
      {:ok, content} -> {:ok, %{name: name, content: content}}
      error -> error
    end
  end

  @impl true
  def handle_async({scope, action, id} = job, result, socket) do
    socket = update(socket, :jobs, &MapSet.delete(&1, job))

    case observe_scope(socket) do
      {:changed, current} ->
        {:noreply, current}

      {:same, current} ->
        if scope_token(current.assigns) == scope do
          {:noreply, current |> apply_action_result(action, id, result) |> refresh_data()}
        else
          {:noreply, current}
        end
    end
  end

  defp apply_action_result(socket, :changes, id, {:ok, {:ok, content}}) do
    if issue_id(socket) == id, do: assign(socket, :inspection, %{kind: :changes, content: content}), else: socket
  end

  defp apply_action_result(socket, :artifact, id, {:ok, {:ok, artifact}}) do
    if issue_id(socket) == id, do: assign(socket, :inspection, Map.put(artifact, :kind, :artifact)), else: socket
  end

  defp apply_action_result(socket, action, id, {:ok, {:ok, view}}) when action in [:save_answer, :queue_request, :check_answer],
    do: accept_request_result(socket, id, view)

  defp apply_action_result(socket, action, id, result) when action in [:save_answer, :queue_request, :check_answer],
    do: update(socket, :request_errors, &Map.put(&1, id, request_failure(action, result)))

  defp apply_action_result(socket, :stop, nil, {:ok, {:ok, %{run: %{phase: "stopping"}}}}),
    do: put_action_notice(socket, nil, :stop, "Stop requested. Intake is paused while the previous worker exits.")

  defp apply_action_result(socket, :requeue_hold, id, {:ok, {:ok, %{paused: true}}}),
    do: put_action_notice(socket, id, :recover, "Next run queued for the registered worktree. Intake is paused.")

  defp apply_action_result(socket, action, id, {:ok, {:error, reason}}),
    do: put_action_notice(socket, id, action, failure(action, reason))

  defp apply_action_result(socket, action, id, {:exit, _}),
    do: put_action_notice(socket, id, action, failure(action, :runtime_unavailable))

  defp apply_action_result(socket, :telegram_setup, nil, {:ok, :ok}) do
    socket
    |> put_action_notice(nil, :telegram_connected, Map.fetch!(@action_success, :telegram_setup))
    |> update(:action_notices, &Map.delete(&1, {nil, :telegram_setup}))
  end

  defp apply_action_result(socket, action, id, _confirmed) do
    message = Map.get(@action_success, action, "The runtime confirmed the action.")
    put_action_notice(socket, id, action, message)
  end

  defp accept_request_result(socket, id, view) do
    socket =
      if view[:kind] == :legacy do
        update(socket, :legacy_operations, &[view | Enum.reject(&1, fn item -> item.operation_id == view.operation_id end)])
      else
        update(socket, :requests, &Map.put(&1, view.issue_id, view))
      end

    key = {scope_token(socket.assigns), id}

    socket
    |> update(:request_errors, &Map.delete(&1, id))
    |> update(:request_draft, fn drafts -> if view[:receipt], do: Map.delete(drafts, key), else: drafts end)
  end

  defp refresh_data(socket) do
    case observe_scope(socket) do
      {:changed, current} -> current
      {:same, current} -> refresh_scoped_data(current)
    end
  end

  defp refresh_scoped_data(socket) do
    scope = socket.assigns.draft_scope
    options = [operator: true, factory: true, scope_id: scope]
    payload = Presenter.state_payload(orchestrator(), @snapshot_timeout_ms, options)

    socket =
      case payload do
        %{scope_id: ^scope} -> assign(socket, payload: scoped_diagnostics(payload), fresh: :live)
        _ -> assign(socket, :fresh, if(socket.assigns.payload, do: :stale, else: :unavailable))
      end

    socket =
      socket
      |> assign(board: OperatorBoard.snapshot_for(scope), refresh_queued: false, now: DateTime.utc_now())
      |> refresh_requests()
      |> load_view()
      |> refresh_request_modal()
      |> expire_stop()
      |> expire_external_confirmation()

    {_status, current} = observe_scope(socket)
    current
  end

  defp scoped_diagnostics(%{diagnostics_available: false} = payload), do: %{payload | codex_totals: nil}
  defp scoped_diagnostics(payload), do: payload

  defp refresh_workflow_view(socket), do: assign(socket, :workflow_view, ProjectWorkflowSettings.status(socket.assigns.settings.project))

  defp scope_event("save_workflow_settings", _params, %{assigns: %{setup_required: true}} = socket), do: {:cont, socket}
  defp scope_event(_event, _params, %{assigns: %{setup_required: true}} = socket), do: {:halt, socket}

  defp scope_event(event, params, socket) do
    case observe_scope(socket) do
      {:changed, current} -> {:halt, current}
      {:same, current} -> scope_form(event, params, current)
    end
  end

  defp save_workflow_settings(socket, %{"workflow_scope" => token, "revision" => revision, "linear_project" => board, "promote_backlog" => value})
       when is_binary(board) and byte_size(board) <= 128 and value in ["true", "false"] do
    assigns = socket.assigns
    form = assigns.workflow_form
    project = Project.current()

    with true <- writable?(socket) and connected?(socket),
         true <- assigns.setup_required or is_binary(assigns.draft_scope),
         true <- assigns.live_action == :settings and settings_tab(assigns) == "workflow",
         true <- is_binary(token) and token == assigns.workflow_token and project == assigns.project,
         %{editable: true, revision: ^revision} <- form do
      update_workflow_settings(socket, project, form, String.trim(board), value == "true")
    else
      _ -> workflow_error(socket, "Reopen Workflow settings on the local dashboard before saving.")
    end
  end

  defp save_workflow_settings(socket, _params), do: workflow_error(socket, "Enter a valid Linear project slug ID and try again.")

  defp update_workflow_settings(socket, project, form, board, promote_backlog) do
    case ProjectWorkflowSettings.save(project, form.revision, board, promote_backlog) do
      {:ok, view} ->
        assign(socket, workflow_view: view, workflow_form: view, workflow_feedback: %{success: "Workflow settings saved."})

      {:error, message} ->
        view = ProjectWorkflowSettings.status(project)

        draft =
          if view.revision == form.revision do
            %{form | board: board, promote_backlog: promote_backlog}
          else
            view
          end

        socket
        |> assign(workflow_view: view, workflow_form: draft)
        |> workflow_error(message)
    end
  end

  defp workflow_error(socket, message), do: assign(socket, :workflow_feedback, %{error: message})

  defp scope_form(event, params, socket) when event in @bound_forms do
    if socket.assigns.draft_scope != nil && (params["scope"] || "") == scope_token(socket.assigns),
      do: {:cont, assign(socket, :scope_notice, nil)},
      else: {:halt, assign(socket, :scope_notice, "The runtime scope changed. Reopen the current issue to continue.")}
  end

  defp scope_form(_event, _params, socket), do: {:cont, assign(socket, :scope_notice, nil)}

  defp observe_scope(socket) do
    scope = effective_scope()

    if scope == socket.assigns.draft_scope,
      do: {:same, socket},
      else: {:changed, reset_scope(socket, scope)}
  end

  defp effective_scope, do: OperatorScope.observation_id()
  defp scope_token(%{draft_scope: id, scope_epoch: epoch}) when is_binary(id), do: "#{id}:#{epoch}"
  defp scope_token(_assigns), do: ""
  defp history_scope(:memory), do: :current
  defp history_scope(scope), do: scope

  defp reset_scope(socket, scope) do
    %{view: view, query: original_query} = socket.assigns.params
    previous = Map.reject(original_query, fn {_key, value} -> value in [nil, ""] end)
    query = Map.drop(previous, @scope_queries)
    project = Project.current() || %{}
    generation = socket.assigns.scope_epoch + 1
    socket = Enum.reduce(socket.assigns.jobs, socket, &cancel_async(&2, &1))

    socket =
      socket
      |> assign(%{
        draft_scope: scope,
        scope_epoch: generation,
        scope_notice: "Runtime scope changed. Reopen the item for the current project.",
        params: %{view: view, query: query},
        project: project,
        project_name: project["name"] || "Symphony",
        catalogue: scope == :memory && socket.assigns.writable,
        settings: Config.settings!()
      })
      |> clear_scope_data()
      |> apply_params(view, query, view)

    if connected?(socket) do
      :ok = OperatorBoard.refresh()
      send(self(), :runtime_refresh)

      if previous == query,
        do: socket,
        else: patch(socket, %{}, replace: true)
    else
      socket
    end
  end

  defp clear_scope_data(socket) do
    assign(socket, %{
      board: nil,
      payload: nil,
      fresh: :loading,
      notice: nil,
      run: nil,
      selected_run: nil,
      run_issue: nil,
      selected_stage: nil,
      selected_agent: nil,
      agent_search: "",
      board_search: "",
      board_move_notice: nil,
      milestone: "",
      recent: [],
      issue: nil,
      history: @empty_history,
      history_limit: 50,
      inspection: nil,
      confirm_stop: nil,
      external_confirm: nil,
      definition: false,
      action_notices: %{},
      jobs: MapSet.new(),
      metrics: nil,
      event_page: nil,
      event_detail: nil,
      event_detail_unavailable: false,
      event_previous: %{},
      event_filters: @empty_event_filters,
      telegram: nil,
      workflow_form: socket.assigns.workflow_view,
      workflow_token: workflow_token(socket.assigns.workflow_view),
      workflow_feedback: %{},
      requests: %{},
      legacy_operations: [],
      request_modal: nil,
      request_draft: %{},
      request_errors: %{},
      recovery_draft: nil,
      native_requests_current: false,
      legacy_requests_current: false
    })
  end

  defp refresh_requests(%{assigns: %{writable: true, fresh: :live}} = socket) do
    scope = socket.assigns.draft_scope
    params = %{"expected_scope" => scope}

    socket =
      case Orchestrator.operator_control(orchestrator(), :request_list, params) do
        {:ok, %{requests: requests, scope_id: ^scope}} ->
          assign(socket, requests: requests, native_requests_current: true)

        _ ->
          assign(socket, :native_requests_current, false)
      end

    case OperatorDecision.operations(orchestrator: orchestrator(), expected_scope: scope) do
      {:ok, operations} -> assign(socket, legacy_operations: operations, legacy_requests_current: true)
      _ -> assign(socket, :legacy_requests_current, false)
    end
  end

  defp refresh_requests(socket), do: socket

  defp load_view(socket) do
    socket =
      case socket.assigns.live_action do
        action when action in [:workflow, :agents] -> load_run(socket)
        :board -> load_issue(socket)
        :events -> load_events(socket)
        :analytics -> assign(socket, :metrics, ProjectMetrics.window(socket.assigns.period))
        :settings -> load_telegram(socket)
      end

    if socket.assigns.live_action != :board && socket.assigns.issue, do: assign(socket, :issue, nil), else: socket
  end

  defp load_run(socket) do
    runs = active_runs(socket.assigns.payload)
    requested = socket.assigns.selected_run
    identifier = socket.assigns.run_issue
    scope = history_scope(socket.assigns.draft_scope)

    run =
      if is_binary(requested) do
        Enum.find(runs, &(&1.key == requested && (is_nil(identifier) || &1.issue_identifier == identifier))) ||
          saved_run(identifier, requested, socket.assigns.board, scope)
      else
        List.first(runs)
      end

    recent =
      if run && run[:attempt_id] do
        options = [
          issue: run.issue_identifier,
          issue_id: run.issue_id,
          run_id: run.attempt_id,
          limit: 20,
          scope_id: scope
        ]

        RunHistory.project_events(options, history_server()).events
      else
        []
      end

    assign(socket, run: run, recent: recent)
  end

  defp active_runs(nil), do: []

  defp active_runs(payload) do
    running =
      Enum.map(payload.running, fn run ->
        Map.merge(run, %{key: run[:attempt_id] || "#{run.issue_id}:#{run.started_at}", live: true, label: "Running"})
      end)

    blocked =
      Enum.map(payload.blocked, fn run ->
        Map.merge(run, %{key: run[:attempt_id] || "#{run.issue_id}:#{run.blocked_at}", live: false, label: "Waiting for input", status: "waiting"})
      end)

    Enum.sort_by(running ++ blocked, &{!&1.live, &1.issue_identifier, &1.key})
  end

  defp saved_run(identifier, attempt, board, scope) when is_binary(identifier) and is_binary(attempt) do
    issue = board_issue(board, identifier)

    case Enum.find(RunHistory.project_sessions(identifier, history_server(), scope).sessions, &saved_run_match?(&1, attempt, issue)) do
      nil -> nil
      run -> Map.merge(run, %{attempt_id: run.id, key: run.id, live: false, label: "Saved"})
    end
  end

  defp saved_run(_, _, _, _), do: nil

  defp saved_run_match?(run, attempt, nil), do: run.id == attempt
  defp saved_run_match?(run, attempt, issue), do: run.id == attempt && run.issue_id == issue.id

  defp load_issue(socket) do
    selected = board_issue(socket.assigns.board, socket.assigns.params.query["issue"])
    previous_id = issue_id(socket)
    socket = assign(socket, :issue, selected)

    socket =
      if issue_id(socket) != previous_id do
        assign(socket, %{
          history: @empty_history,
          history_limit: 50,
          inspection: nil,
          confirm_stop: nil,
          recovery_draft: nil
        })
      else
        socket
      end

    load_board_history(socket)
  end

  defp board_issue(%{issues: issues}, identifier) when is_binary(identifier),
    do: Enum.find(issues, &(&1.identifier == identifier))

  defp board_issue(_, _), do: nil

  defp load_board_history(%{assigns: %{issue: nil}} = socket), do: assign(socket, :history, @empty_history)

  defp load_board_history(%{assigns: %{issue: issue}} = socket) do
    old = socket.assigns.history
    scope = history_scope(socket.assigns.draft_scope)
    %{sessions: sessions, error: history_error} = RunHistory.project_sessions(issue.identifier, history_server(), scope)
    sessions = Enum.filter(sessions, &(&1.issue_id == issue.id))
    run = Enum.find(sessions, &(&1.id == old.run_id)) || List.first(sessions)
    events = history_events(run, old.kind, socket.assigns.history_limit, scope)

    assign(socket, :history, %{
      runs: sessions,
      run_id: run && run.id,
      kind: old.kind,
      events: events.events,
      more: events.cursor != nil,
      truncated: events.retention_gap,
      error: history_error || events.error
    })
  end

  defp history_events(nil, _kind, _limit, _scope) do
    %{events: [], cursor: nil, error: nil, retention_gap: false}
  end

  defp history_events(run, kind, limit, scope) do
    filter = if kind in @history_kinds, do: kind
    opts = [issue: run.issue_identifier, issue_id: run.issue_id, run_id: run.id, kind: filter, scope_id: scope]
    history_pages(opts, limit, nil, [])
  end

  defp history_pages(opts, limit, cursor, events) do
    requested = min(limit, 100)
    page = RunHistory.project_events([limit: requested, cursor: cursor] ++ opts, history_server())
    all = events ++ page.events

    if limit > requested && page.cursor && !page.error,
      do: history_pages(opts, limit - requested, page.cursor, all),
      else: %{page | events: all}
  end

  defp load_events(socket) do
    filters = socket.assigns.event_filters
    cursor = socket.assigns.params.query["cursor"]
    scope = history_scope(socket.assigns.draft_scope)

    opts = [
      issue: filters.issue,
      run_id: filters.run,
      kind: nil_if_empty(filters.kind),
      search: filters.search,
      sort: if(filters.sort == "oldest", do: :oldest, else: :newest),
      cursor: cursor,
      scope_id: scope
    ]

    page = RunHistory.project_events(opts, history_server())
    detail_key = socket.assigns.params.query["event"]
    event = Enum.find(page.events, &(FactoryEvents.event_key(&1) == detail_key)) || fetch_event(detail_key, filters, scope)

    unavailable = is_binary(detail_key) && is_nil(event)
    assign(socket, event_page: page, event_detail: event, event_detail_unavailable: unavailable)
  end

  defp fetch_event(key, filters, scope) when is_binary(key) do
    with [identifier, issue_id, run_id, id] <- String.split(key, "~", parts: 4),
         true <- filters.issue in [nil, identifier] and filters.run in [nil, run_id],
         {id, ""} when id > 0 <- Integer.parse(id) do
      opts = [issue: identifier, issue_id: issue_id, run_id: run_id, event_id: id, limit: 1, scope_id: scope]
      RunHistory.project_events(opts, history_server()).events |> List.first()
    else
      _ -> nil
    end
  end

  defp fetch_event(_, _, _), do: nil

  defp load_telegram(socket) do
    telegram = OperatorTelegram.snapshot(OperatorTelegram, socket.assigns.draft_scope)
    telegram = if socket.assigns.writable, do: telegram, else: Map.take(telegram, [:status, :last_test])
    assign(socket, :telegram, Map.merge(%{error: nil, pairing_url: nil}, telegram))
  end

  defp request_action(socket, action, fingerprint, value) do
    id = request_modal_id(socket.assigns)
    scope = socket.assigns.draft_scope

    with %{fingerprint: ^fingerprint} = request <- current_request(socket),
         true <- writable?(socket) && request_fresh?(request, socket.assigns),
         true <- request_action_allowed?(action, request) do
      socket = update(socket, :request_errors, &Map.delete(&1, id))
      begin_action(socket, action, id, fn -> perform_request_action(action, request, value, scope) end)
    else
      false -> reject_request_action(socket, id, "This request can no longer accept that action.")
      _ -> reject_request_action(socket, id, "The request changed. Review the current answer and try again.")
    end
  end

  defp reject_request_action(socket, id, message),
    do: {:noreply, update(socket, :request_errors, &Map.put(&1, id, message))}

  defp request_action_allowed?(:save_answer, request), do: request[:answer_allowed] == true && is_nil(request[:receipt])
  defp request_action_allowed?(:queue_request, request), do: request[:queue_allowed] == true
  defp request_action_allowed?(:check_answer, request), do: request[:kind] == :legacy && request[:status] in [:unconfirmed, :answer_saved] && is_binary(request[:operation_id])

  defp perform_request_action(:save_answer, %{kind: :legacy, issue_id: id, address: address}, answer, scope) do
    options = [orchestrator: orchestrator(), expected_scope: scope]

    with %{issues: issues, error: nil} <- OperatorBoard.snapshot_for(scope),
         %{} = item <- Enum.find(issues, &(&1.id == id)),
         {:ok, ^address} <- OperatorDecision.address(item, options) do
      OperatorDecision.submit(item, answer, :browser, options)
    else
      _ -> {:error, :stale_request}
    end
  end

  defp perform_request_action(:save_answer, request, answer, scope),
    do:
      Orchestrator.operator_control(orchestrator(), :request_reply, %{
        "address" => request.address,
        "answer" => answer,
        "source" => "browser",
        "expected_scope" => scope
      })

  defp perform_request_action(:queue_request, request, _answer, scope) do
    params = %{"address" => request.address, "hold_id" => request.hold_id, "expected_scope" => scope}
    Orchestrator.operator_control(orchestrator(), :request_queue, params)
  end

  defp perform_request_action(:check_answer, request, _answer, scope) do
    OperatorDecision.reconcile(request.operation_id, orchestrator: orchestrator(), expected_scope: scope)
  end

  defp current_request_candidates(%{assigns: assigns}) do
    {item, run} = request_source(assigns)
    id = if item, do: item.id, else: run && run.issue_id
    scope = assigns.draft_scope

    native_request_views(assigns.requests[id], run, provider_scope(scope)) ++
      FactoryRequests.legacy(item, assigns.legacy_operations, scope) ++
      agent_waits(run)
  end

  defp request_source(%{live_action: :workflow, run: %{} = run, board: board}),
    do: {board_issue(board, run.issue_identifier), run}

  defp request_source(%{live_action: :board, params: %{query: %{"request_issue" => identifier}}, board: board}) when is_binary(identifier),
    do: {board_issue(board, identifier), nil}

  defp request_source(%{live_action: :board, issue: issue}), do: {issue, nil}
  defp request_source(_assigns), do: {nil, nil}

  defp native_request_views(nil, _run, _scope), do: []

  defp native_request_views(request, run, scope) do
    [request | request[:history] || []]
    |> Enum.filter(fn %{attempt_id: attempt, source_attempt_id: source} -> is_nil(run) || run[:attempt_id] in [attempt, source] end)
    |> Enum.map(&FactoryRequests.present(Map.put(&1, :scope, scope)))
  end

  defp agent_waits(nil), do: []

  defp agent_waits(run) do
    workflow = FactoryWorkflow.present(run[:workflow], run.live, nil, nil)
    Enum.map(workflow.waits, &Map.put(&1, :identifier, run.issue_identifier))
  end

  defp request_path_params(%{assigns: %{live_action: :workflow, run: %{} = run}}, id),
    do: %{"request" => id, "session" => run.key, "session_issue" => run.issue_identifier}

  defp request_path_params(_socket, id), do: %{"request" => id}

  defp align_request_modal(%{assigns: %{request_modal: %{dom_id: id}}} = socket, id), do: socket
  defp align_request_modal(socket, _id), do: assign(socket, :request_modal, nil)

  defp current_request(socket) do
    case socket.assigns.params.query["request"] do
      id when is_binary(id) -> Enum.find(current_request_candidates(socket), &(&1.dom_id == id))
      _ -> nil
    end
  end

  defp refresh_request_modal(socket) do
    if current = current_request(socket), do: assign(socket, :request_modal, current), else: socket
  end

  defp make_model(assigns) do
    assigns
    |> session_model()
    |> runtime_model()
    |> board_model()
    |> request_model()
  end

  defp session_model(assigns) do
    run = if assigns.live_action in [:workflow, :agents], do: assigns.run
    report = run && run[:workflow]
    live = match?(%{live: true}, run)
    workflow = FactoryWorkflow.present(report, live, assigns.selected_stage, assigns.selected_agent)
    directory_report = if is_nil(run), do: configured_workflow(assigns.settings), else: report

    assigns
    |> assign_run_context(run)
    |> assign(
      workflow: workflow,
      directory: FactoryWorkflow.present(directory_report, live, nil, assigns.selected_agent),
      active_runs: active_runs(assigns.payload)
    )
  end

  defp assign_run_context(assigns, nil) do
    assign(assigns, run_key: nil, elapsed: nil, saved_stage: nil, blocker: nil, run_evidence: nil)
  end

  defp assign_run_context(assigns, run) do
    blocked = (assigns.payload || %{})[:blocked] || []
    issue = board_issue(assigns.board, run.issue_identifier) || %{}

    evidence =
      if match?(%{error: nil}, assigns.board) && is_binary(issue[:id]) && issue.id == run.issue_id,
        do: path(assigns.base, "board", %{issue: issue.identifier, evidence: "saved"})

    assign(assigns,
      run_key: run.key,
      elapsed: elapsed(run, assigns.now),
      saved_stage: issue[:stage],
      blocker: Enum.find(blocked, &(&1.issue_id == run.issue_id)),
      run_evidence: evidence
    )
  end

  defp configured_workflow(settings) do
    case WorkflowReporting.definition(settings.workflow_reporting) do
      {:ok, configured} -> configured
      _ -> nil
    end
  end

  defp runtime_model(assigns) do
    holds = get_in(assigns.payload, [:operator, :holds]) || %{}
    running = (assigns.payload || %{})[:running] || []
    active = MapSet.new(running, & &1.issue_id)
    external = (assigns.payload || %{})[:external_control]

    assign(assigns,
      external: external,
      external_confirming: external_confirmation?(assigns.external_confirm, external),
      counts: if(external[:available] != false, do: (assigns.payload || %{})[:counts]),
      intake: intake(assigns.payload),
      intake_status: intake_status(assigns.payload, assigns.workflow_view),
      intake_disabled: intake_disabled?(assigns, external),
      global_jobs: job_actions(assigns.jobs, nil),
      holds: holds,
      held_count: Enum.count(holds, fn {id, _hold} -> !MapSet.member?(active, id) end),
      running: running,
      attention: attention(assigns.board, holds),
      event_issues: event_issues(assigns),
      settings_tab: settings_tab(assigns)
    )
  end

  defp intake_disabled?(assigns, external) do
    !ManagedProject.admitted?() or assigns.fresh != :live or get_in(assigns.payload, [:operator, :error]) != nil or
      match?(%{selected: false, intake: "paused"}, external)
  end

  defp external_confirmation?({id, revision}, %{selected: true, run: %{id: id, active: true, held: false}} = control),
    do: revision == to_string(control.revision)

  defp external_confirmation?(_, _), do: false

  defp recovery_key(%{issue: %{id: id, revision: revision}} = assigns) do
    hold = get_in(assigns.payload, [:operator, :holds, id])
    token = if map_size(assigns.project) > 0, do: OperatorBoard.review_token(hold)
    {scope_token(assigns), id, revision, token}
  end

  defp recovery_key(_), do: nil

  defp recovery_draft(assigns) do
    key = recovery_key(assigns)

    case assigns.recovery_draft do
      {^key, fields} -> fields
      _ -> %{}
    end
  end

  defp board_moves_enabled?(assigns, external) do
    assigns.writable && controls_enabled?() && assigns.fresh == :live && is_binary(assigns.draft_scope) &&
      match?(%{error: nil, updated_at: time} when is_binary(time), assigns.board) &&
      (is_nil(assigns.workflow_view) || assigns.workflow_view.status == :ready) &&
      external_board_controls?(external)
  end

  defp external_board_controls?(nil), do: not Config.external_observer?()
  defp external_board_controls?(external), do: match?(%{available: true, selected: true, board_move: true}, external)

  defp board_request(_assigns, nil), do: nil

  defp board_request(assigns, item) do
    request = assigns.requests[item.id]

    current =
      if assigns.native_requests_current do
        native_request_views(request, nil, provider_scope(assigns.draft_scope))
      else
        []
      end

    saved = FactoryRequests.legacy(item, assigns.legacy_operations, assigns.draft_scope)

    Enum.find(current ++ saved, &(&1.status in [:open, :held]))
  end

  defp board_blocker(assigns, item, decision) do
    blocked = (assigns.payload || %{})[:blocked] || []
    external = assigns.external && assigns.external.run

    cond do
      decision -> "Waiting for owner"
      match?(%{issue: issue, active: true, phase: "needs_decision"} when issue == item.identifier, external) -> "Waiting for owner · Telegram"
      match?(%{issue: issue, active: true, phase: "blocked"} when issue == item.identifier, external) -> "External controller blocked"
      Enum.any?(blocked, &(&1.issue_id == item.id)) -> "Runtime blocked"
      true -> nil
    end
  end

  defp board_controls(assigns) do
    items = (assigns.board || %{})[:issues] || []
    {backlog, _todo} = BoardQueue.names(assigns.settings.project)

    Enum.reduce(items, {%{}, %{}, %{}}, fn item, {blockers, decisions, movable} ->
      decision = board_request(assigns, item)
      blocker = board_blocker(assigns, item, decision)
      blockers = if blocker, do: Map.put(blockers, item.id, blocker), else: blockers
      decisions = if decision, do: Map.put(decisions, item.id, decision.action), else: decisions

      eligible = movable_card?(item, backlog) and not Map.has_key?(assigns.holds, item.id) and is_nil(blocker)
      {blockers, decisions, if(eligible, do: Map.put(movable, item.id, true), else: movable)}
    end)
  end

  defp movable_card?(item, backlog) do
    item.state == backlog && item[:state_type] == "backlog" && is_binary(item[:revision]) && is_nil(item[:move_blocker])
  end

  defp board_model(assigns) do
    issue_id = (assigns.issue || %{})[:id]
    {blockers, decisions, movable} = board_controls(assigns)

    assign(assigns,
      board_model: FactoryBoard.present(assigns.board, assigns.holds, assigns.board_mode, assigns.milestone, assigns.board_search, blockers),
      board_blockers: blockers,
      board_decisions: decisions,
      board_movable: movable,
      board_moves_enabled: board_moves_enabled?(assigns, assigns.external),
      board_moves_pending: for({_, :move_to_todo, id} <- assigns.jobs, do: id),
      issue_run: Enum.find(assigns.running, &(&1.issue_id == issue_id)),
      issue_hold: assigns.holds[issue_id],
      issue_actions: issue_notices(assigns, issue_id),
      issue_busy: job_actions(assigns.jobs, issue_id),
      issue_recovery_draft: recovery_draft(assigns)
    )
  end

  defp request_model(assigns) do
    requests = current_request_candidates(%{assigns: assigns})
    [owner | prior] = Enum.filter(requests, &(&1.tone in ["owner", "resolved"])) ++ [nil]
    id = request_modal_id(assigns)
    current = Enum.find(requests, &(&1.dom_id == id))

    assign(assigns,
      intent: owner,
      prior_requests: Enum.reject(prior, &is_nil/1),
      request_fresh: request_fresh?(current, assigns),
      request_discard_draft: expired_request?(assigns, current),
      active_request_error: assigns.request_errors[id],
      active_request_draft: assigns.request_draft[{scope_token(assigns), id}] || %{},
      active_request_busy: request_busy(assigns),
      request_status_label: owner && owner.label
    )
  end

  defp eligible_request_drafts(assigns) do
    %{
      native: eligible_native_drafts(assigns),
      legacy: eligible_legacy_drafts(assigns)
    }
  end

  defp eligible_native_drafts(%{
         fresh: :live,
         native_requests_current: true,
         requests: requests,
         payload: %{operator: %{error: nil}}
       }) do
    for {_id, request} <- requests, request[:answer_allowed] == true, is_nil(request[:receipt]), into: %{} do
      {FactoryRequests.draft_family(request), request.revision}
    end
  end

  defp eligible_native_drafts(_), do: nil

  defp eligible_legacy_drafts(
         %{
           fresh: :live,
           legacy_requests_current: true,
           board: %{issues: issues, error: nil},
           payload: %{operator: %{error: nil}}
         } = assigns
       ) do
    saved = MapSet.new(assigns.legacy_operations, &{&1.issue_id, &1.request_id, &1.revision})

    for item <- issues,
        item.state_type == "backlog",
        !item.comments_incomplete,
        decision = item.decision,
        !MapSet.member?(saved, {item.id, decision.id, item.workpad_updated_at}),
        into: %{} do
      request = %{kind: :legacy, issue_id: item.id, request_id: decision.id}
      {FactoryRequests.draft_family(request), item.workpad_updated_at}
    end
  end

  defp eligible_legacy_drafts(_), do: nil
  defp eligible_request_drafts_json(assigns), do: Jason.encode!(eligible_request_drafts(assigns))

  defp expired_request?(%{request_modal: %{kind: :legacy}, legacy_requests_current: true, board: %{error: nil}}, nil), do: true

  defp expired_request?(%{request_modal: %{kind: kind}, fresh: :live, native_requests_current: true}, nil)
       when kind in [:numbered, :written], do: true

  defp expired_request?(_assigns, _current), do: false

  @impl true
  def render(%{setup_required: true} = assigns) do
    ~H"""
    <.shell id="factory-dashboard" base={@base} view={@live_action} title={@title} context={@project_name} setup={true} writable={@writable}>
      <span hidden id="factory-project-setup" data-setup-project={@project["id"]}></span>
      <%= if @live_action == :settings do %>
        <FactorySettings.settings base={@base} tab="workflow" project={@project} project_name={@project_name} settings={@settings}
          writable={@writable} attention={[]} setup_required={true} workflow_view={@workflow_view} workflow_form={@workflow_form}
          workflow_token={@workflow_token} workflow_feedback={@workflow_feedback} />
      <% else %>
        <FactorySettings.workflow_alert workflow={@workflow_view} href={workflow_settings_url(@base, false)} />
        <p :if={@workflow_view && @workflow_view.status == :ready} class="notice" role="status">
          {@workflow_view.message || "Workflow settings saved. Starting the project dashboard…"}
        </p>
      <% end %>
    </.shell>
    """
  end

  def render(assigns) do
    assigns = assigns |> make_model() |> assign(:scope_token, scope_token(assigns))

    ~H"""
    <.shell id="factory-dashboard" base={@base} view={@live_action} title={@title} context={@project_name}
      counts={@counts} intake={@intake} intake_status={@intake_status} control_revision={@external && @external.revision} intake_disabled={@intake_disabled}
      intake_pending={Enum.find(@global_jobs, &(&1 in [:pause, :resume_intake]))}
      writable={@writable} catalogue={@catalogue} scope_token={@scope_token}
      definition={is_integer((if @live_action == :agents, do: @directory, else: @workflow).report[:version])} selection={%{session: @selected_run, session_issue: @run_issue}}>
      <:scope :if={@live_action == :analytics}>
        <form class="range-select" phx-change="select_period" id="factory-period-form">
          <.icon name="calendar" size={15} />
          <label for="factory-period" class="sr-only">Analytics period</label>
          <select id="factory-period" name="period">
            <option value="7" selected={@period == 7}>Last 7 UTC dates</option>
            <option value="14" selected={@period == 14}>Last 14 UTC dates</option>
          </select>
          <.icon name="down" size={14} />
        </form>
      </:scope>
      <span id="factory-draft-scope" phx-hook="FactoryDraftScope"
        data-owner-draft-scope={if @writable && is_binary(@draft_scope), do: @draft_scope, else: ""}
        data-draft-eligibility={eligible_request_drafts_json(assigns)} hidden></span>
      <p :if={@scope_notice} class="notice" role="status">{@scope_notice}</p>
      <FactorySettings.workflow_alert :if={@live_action != :settings || @settings_tab != workflow_settings_tab(@managed_project)}
        workflow={@workflow_view} href={workflow_settings_url(@base, @managed_project)}
        label={if @managed_project, do: "Open Projects settings", else: "Open Workflow settings"} />
      <span :if={@writable} id="factory-alert-service" phx-hook="FactoryNotifications" data-attention={Jason.encode!(@attention)} hidden></span>
      <p :if={@fresh == :stale} class="notice" role="status">Snapshot stale · Last update <time datetime={@payload.generated_at}>{utc_time(@payload.generated_at)}</time></p>
      <p :if={@fresh == :unavailable} class="notice" role="status">Runtime snapshot unavailable</p>
      <p :if={@fresh == :loading} class="notice" role="status">Loading runtime snapshot…</p>
      <p :if={!@external && get_in(@payload, [:operator, :error])} class="notice factory-alert-error" role="status">
        Operator state unavailable. Intake stays paused while the runtime checks its private state.
      </p>
      <p :if={@notice && @live_action == :board && @board && @board.refreshing} class="notice" role="status">{@notice}</p>
      <p :if={@action_notices[{nil, :intake}]} class="notice" role="status">{@action_notices[{nil, :intake}]}</p>
      <p :if={@selected_run && !@run && @fresh == :live && @live_action in [:workflow, :agents]} class="notice" role="status">
        This session is no longer available. Select an active session to continue.
      </p>
      <p :if={@request_status_label && !@request_modal && @live_action == :workflow} id="factory-owner-notice" class="sr-only" role="status">{@request_status_label}</p>
      <%= case @live_action do %>
        <% :workflow -> %>
          <.external_session :if={@external} control={@external} notice={@action_notices[{nil, :external_run}]} confirming={@external_confirming} writable={@writable && @fresh == :live} scope_token={@scope_token}
            busy={:stop in @global_jobs || :resume_run in @global_jobs} />
          <FactoryWorkflow.workflow :if={!@external} model={@workflow} run={@run} runs={@active_runs} run_key={@run_key} fresh={@fresh}
            request={@intent} recent={@recent} inspection={!!(@selected_stage || @selected_agent)} trace={@trace} base={@base}
            payload={@payload} elapsed={@elapsed} saved_stage={@saved_stage} blocked={@blocker} holds={@held_count} evidence_path={@run_evidence} />
        <% :agents -> %>
          <FactoryWorkflow.directory model={@directory} search={@agent_search} recent={@recent}
            trace={@trace} inspection={!!(@selected_stage || @selected_agent)} />
        <% :board -> %>
          <FactoryBoard.board board={@board} model={@board_model} mode={@board_mode} milestone={@milestone} search={@board_search} holds={@holds} running={@running}
            deliveries={get_in(@payload, [:operator, :deliveries]) || %{}} blockers={@board_blockers} decisions={@board_decisions}
            movable={@board_movable} moves_pending={@board_moves_pending} move_result={@board_move_notice}
            move_enabled={@board_moves_enabled} scope_token={@scope_token} />
          <p :if={@params.query["issue"] && !@issue && @board && @board.updated_at} class="notice" role="status">This issue is unavailable in this project.</p>
          <FactoryBoard.drawer :if={@issue} item={@issue} run={@issue_run} hold={@issue_hold} board={@board} payload={@payload}
            inspection={@inspection} history={@history} confirm_stop={@confirm_stop} writable={@writable && @fresh == :live && !@external}
            saved_work={@params.query["evidence"] == "saved"}
            project_profile={map_size(@project) > 0} request={@intent} prior_requests={@prior_requests} base={@base} action_notices={@issue_actions} busy={@issue_busy} recovery_draft={@issue_recovery_draft} scope_token={@scope_token}>
            <:external_run :if={@external && (!@external.available || (@external.run && @external.run.issue == @issue.identifier))}>
              <.external_session control={@external} notice={@action_notices[{nil, :external_run}]} confirming={@external_confirming} writable={@writable && @fresh == :live} scope_token={@scope_token} busy={:stop in @global_jobs || :resume_run in @global_jobs} />
            </:external_run>
          </FactoryBoard.drawer>
        <% :events -> %>
          <FactoryEvents.events page={@event_page} filters={@event_filters} recent={if @event_page, do: @event_page.events, else: []}
            previous={is_binary(@params.query["cursor"])} scope={@event_issues} base={@base} />
          <FactoryEvents.details :if={@event_detail} event={@event_detail} base={@base} />
          <p :if={@event_detail_unavailable} class="notice" role="status">This event is unavailable for the selected project run.</p>
        <% :analytics -> %>
          <FactoryAnalytics.analytics metrics={@metrics} period={@period} payload={@payload} />
        <% :settings -> %>
          <FactorySettings.settings base={@base} tab={@settings_tab} project={@project} project_name={@project_name} settings={@settings}
            telegram={@telegram} external_owner={!!@external} writable={@writable && @draft_scope != nil} attention={@attention} intake={@intake_status || @intake} busy={@global_jobs}
            managed={@managed_project} manager_origin={@manager_origin}
            runtime_port={Config.server_port()} scope_token={@scope_token}
            workflow_view={@workflow_view} workflow_form={@workflow_form} workflow_token={@workflow_token} workflow_feedback={@workflow_feedback}
            notice={@action_notices[{nil, :telegram_renew}] || @action_notices[{nil, :telegram_connected}]}
            token_error={@action_notices[{nil, :telegram_setup}]} test_notice={@action_notices[{nil, :telegram_test}]} />
      <% end %>
      <FactoryWorkflow.definition :if={@definition && (@workflow.report[:version] || @directory.report[:version])}
        model={if @live_action == :agents, do: @directory, else: @workflow} />
      <FactoryRequests.request_dialog :if={@request_modal} request={@request_modal} project={@project_name}
        writable={@writable} fresh={@request_fresh} intake={@intake} linear_state={request_linear_state(@board, @request_modal)}
        busy={@active_request_busy} error={@active_request_error} draft={@active_request_draft} discard_draft={@request_discard_draft} scope_token={@scope_token} />
    </.shell>
    """
  end

  defp request_modal_id(assigns), do: (assigns.request_modal || %{})[:dom_id]

  defp request_busy(%{request_modal: nil}), do: nil

  defp request_busy(assigns) do
    Enum.find([:save_answer, :queue_request, :check_answer], &MapSet.member?(assigns.jobs, {scope_token(assigns), &1, assigns.request_modal.dom_id}))
  end

  defp request_linear_state(board, request), do: (board_issue(board, request[:identifier]) || %{})[:state]

  defp event_issues(assigns) do
    board = (assigns.board || %{})[:issues] || []
    page = (assigns.event_page || %{})[:events] || []
    Enum.sort(Enum.uniq(Enum.map(board, & &1.identifier) ++ Enum.map(page, & &1.issue_identifier) ++ List.wrap(assigns.event_filters.issue)))
  end

  defp attention(board, holds) do
    ((board || %{})[:issues] || [])
    |> Enum.filter(&(&1.attention || holds[&1.id]))
    |> Enum.map(&Map.take(&1, [:id, :identifier, :revision]))
  end

  defp job_actions(jobs, id), do: for({_scope, action, ^id} <- jobs, do: action)

  defp issue_notices(assigns, id) do
    for {{^id, action}, message} <- assigns.action_notices, into: %{}, do: {action, message}
  end

  defp request_fresh?(nil, _assigns), do: false

  defp request_fresh?(%{kind: :legacy}, assigns),
    do: assigns.fresh == :live && assigns.legacy_requests_current && match?(%{error: nil}, assigns.board)

  defp request_fresh?(%{tone: "agent"}, assigns), do: assigns.fresh == :live

  defp request_fresh?(_request, assigns),
    do: assigns.fresh == :live && assigns.native_requests_current && is_nil(get_in(assigns.payload, [:operator, :error]))

  defp expire_stop(%{assigns: %{confirm_stop: attempt}} = socket) when is_binary(attempt) do
    if exact_issue_run?(socket, attempt),
      do: socket,
      else: socket |> assign(:confirm_stop, nil) |> put_action_notice(issue_id(socket), :stop, "The attempt changed. Review the current run before stopping it.")
  end

  defp expire_stop(socket), do: socket

  defp expire_external_confirmation(%{assigns: %{external_confirm: nil}} = socket), do: socket

  defp expire_external_confirmation(socket) do
    control = get_in(socket.assigns.payload, [:external_control])

    if socket.assigns.fresh == :live and external_confirmation?(socket.assigns.external_confirm, control) do
      socket
    else
      socket
      |> assign(:external_confirm, nil)
      |> put_action_notice(nil, :stop, "The run or project status changed. Review the current run before stopping it.")
      |> push_event("external-stop-expired", %{})
    end
  end

  defp exact_issue_run?(socket, attempt) when is_binary(attempt) do
    id = issue_id(socket)
    running = (socket.assigns.payload || %{})[:running] || []
    id != nil && Enum.any?(running, &(&1.issue_id == id && &1[:attempt_id] == attempt))
  end

  defp exact_issue_run?(_, _), do: false

  defp external_action(socket, action, params) do
    control = get_in(socket.assigns.payload, [:external_control])
    scope = socket.assigns.draft_scope
    run = params["run"]
    job = Map.fetch!(%{"pause" => :pause, "resume" => :resume_intake, "stop" => :stop, "resume-run" => :resume_run}, action)

    confirmed = action != "stop" or socket.assigns.external_confirm == {run, params["revision"]}
    socket = assign(socket, :external_confirm, nil)

    if confirmed and current_external_target?(socket, action, params) do
      server = orchestrator()

      begin_action(socket, job, nil, fn ->
        result = ExternalProjectControl.command(scope, action, control.revision, run)
        GenServer.cast(server, :refresh)
        result
      end)
    else
      {:noreply, put_action_notice(socket, nil, job, "The project or run changed. Read the current status before trying again.")}
    end
  end

  defp current_external_target?(socket, action, params) do
    control = get_in(socket.assigns.payload, [:external_control])

    writable?(socket) && socket.assigns.fresh == :live && control && control.available &&
      params["revision"] == to_string(control.revision) && external_target?(action, params["run"], control)
  end

  defp external_target?("pause", nil, %{intake: "enabled"}), do: true
  defp external_target?(_, _, %{selected: false}), do: false
  defp external_target?("stop", id, %{run: %{id: id, active: true, held: false}}), do: true

  defp external_target?("resume-run", id, %{run: %{id: id, active: true, held: true, phase: phase}}),
    do: phase != "stopping"

  defp external_target?("resume", nil, %{intake: "paused"}), do: true
  defp external_target?(_, _, _), do: false

  defp mutate(socket, action, id, params) do
    if writable?(socket) && socket.assigns.fresh == :live do
      {job, operation} = operation(action, params)
      scope = provider_scope(socket.assigns.draft_scope)
      begin_action(socket, job, id, fn -> OperatorOperations.browser(operation, params, orchestrator(), scope) end)
    else
      {:noreply, put_action_notice(socket, id, action, "The local operator controls are unavailable. Refresh the runtime state.")}
    end
  end

  defp operation(:stop, _), do: {:stop, :stop_attempt}
  defp operation(:instruction, _), do: {:instruction, :save_instruction}
  defp operation(:recover, %{"hold_id" => _}), do: {:requeue_hold, :requeue_hold}
  defp operation(:recover, _), do: {:return_to_todo, :return_to_todo}
  defp operation(action, _), do: {action, action}

  defp begin_action(socket, action, id, fun) do
    key = {scope_token(socket.assigns), action, id}
    scope = socket.assigns.draft_scope

    if MapSet.member?(socket.assigns.jobs, key) do
      {:noreply, socket}
    else
      started = socket |> update(:jobs, &MapSet.put(&1, key)) |> start_async(key, fn -> scoped_action(scope, fun) end)
      {:noreply, started}
    end
  end

  defp scoped_action(scope, fun) do
    if effective_scope() == scope, do: fun.(), else: {:error, :stale_scope}
  end

  defp put_action_notice(socket, id, :move_to_todo, message) do
    item = Enum.find((socket.assigns.board || %{})[:issues] || [], &(&1.id == id))
    assign(socket, :board_move_notice, if(item, do: "#{item.identifier} · #{message}", else: message))
  end

  defp put_action_notice(socket, id, action, message) when action in [:pause, :resume_intake],
    do: put_action_notice(socket, id, :intake, message)

  defp put_action_notice(socket, nil, action, message) when action in [:stop, :resume_run],
    do: put_action_notice(socket, nil, :external_run, message)

  defp put_action_notice(socket, id, action, message) when action in [:requeue_hold, :return_to_todo],
    do: put_action_notice(socket, id, :recover, message)

  defp put_action_notice(socket, id, action, message),
    do: update(socket, :action_notices, &Map.put(&1, {id, action}, message))

  defp failure(:move_to_todo, :board_issue_blocked), do: "Review the issue's blocker before moving it to Todo."
  defp failure(:move_to_todo, :todo_state_unavailable), do: "Linear could not find one Todo state on this issue's team."

  defp failure(:move_to_todo, reason) when reason in [:board_move_unconfirmed, :operator_call_unconfirmed],
    do: "Linear did not confirm the move. Refresh the board before trying again."

  defp failure(_action, reason) when reason in [:operator_call_unconfirmed, :resume_unconfirmed],
    do: "The runtime could not confirm the action. Review the current state before trying again."

  defp failure(action, _reason) do
    Map.get(@action_failure, action, "The operation was unavailable or refused. Refresh the current state and try again.")
  end

  defp request_failure(_action, {:ok, {:error, error}}) when error in [:stale_request, :stale_target],
    do: "The request or hold changed. Review the latest status before acting."

  defp request_failure(:save_answer, {:ok, {:error, reason}}) when reason in [:invalid_decision, :invalid_answer],
    do: "Enter a valid answer for the current question."

  defp request_failure(:queue_request, {:ok, {:error, :operator_call_unconfirmed}}),
    do: "The runtime could not confirm whether the next run was queued. Review the current hold before trying again."

  defp request_failure(:save_answer, {:ok, {:error, :operator_call_unconfirmed}}),
    do: "Answer status unconfirmed. Review the current request for a saved receipt."

  defp request_failure(:queue_request, _), do: "The current hold could not be queued. Check the confirmed request and worktree."
  defp request_failure(:check_answer, _), do: "Answer status unconfirmed. The existing receipt remains available when the provider can verify it."
  defp request_failure(_, _), do: "The runtime could not confirm the answer. Check the current request and existing receipt."

  defp intake(%{external_control: %{available: false}}), do: nil
  defp intake(%{operator: %{paused: true}}), do: "Intake paused"
  defp intake(%{operator: %{paused: false}}), do: "Intake enabled"
  defp intake(_), do: nil

  defp intake_status(%{operator: %{paused: true}}, _workflow), do: nil
  defp intake_status(_payload, %{status: status}) when status in [:missing, :invalid], do: "Pickup blocked"
  defp intake_status(_payload, _workflow), do: nil

  defp elapsed(%{live: true, started_at: at}, now) when is_binary(at) do
    {:ok, started, _} = DateTime.from_iso8601(at)
    seconds = max(0, DateTime.diff(now, started))
    "#{div(seconds, 60)}m #{rem(seconds, 60)}s"
  end

  defp elapsed(_, _), do: nil
  defp issue_id(socket), do: (socket.assigns.issue || %{})[:id]

  defp patch(socket, changes, opts \\ []) do
    %{base: base, params: %{view: view, query: query}} = socket.assigns

    query =
      query
      |> retain_run(socket.assigns, view)
      |> Map.merge(changes)
      |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

    push_patch(socket, Keyword.merge([to: path(base, view, query)], opts))
  end

  defp retain_run(query, assigns, view) when view in ["overview", "agents"] do
    Map.merge(%{"session" => assigns.selected_run, "session_issue" => assigns.run_issue}, query)
  end

  defp retain_run(query, _assigns, _view), do: query

  defp view_params(view, params) when view in ["overview", "agents"] do
    take_params(params, ~w(session session_issue agent stage search request)) |> Map.put("trace", mode(params["trace"], ~w(summary activity plan)))
  end

  defp view_params("board", params) do
    take_params(params, ~w(issue milestone search request request_issue))
    |> Map.put("mode", mode(params["mode"], ~w(attention all board)))
    |> Map.put("evidence", mode(params["evidence"], ["saved"]))
  end

  defp view_params("analytics", params), do: %{"period" => mode(params["period"], ~w(7 14))}
  defp view_params("settings", params), do: %{"tab" => mode(params["tab"], ~w(general workflow projects connections telegram runtime))}

  defp view_params("events", params) do
    take_params(params, ~w(issue run search event))
    |> Map.put("cursor", bounded(params["cursor"], 2_000))
    |> Map.put("layout", mode(params["layout"], ~w(table list)))
    |> Map.put("sort", mode(params["sort"], ~w(newest oldest)))
    |> Map.put("kind", mode(params["kind"], @history_kinds))
  end

  defp take_params(params, keys), do: Map.new(keys, &{&1, bounded(params[&1])})
  defp settings_tab(%{setup_required: true}), do: "workflow"
  defp settings_tab(%{managed_project: true, params: %{query: %{"tab" => tab}}}) when tab in ["projects", "connections", "telegram", "runtime"], do: tab
  defp settings_tab(%{managed_project: true}), do: "projects"
  defp settings_tab(%{workflow_view: nil, params: %{query: %{"tab" => "workflow"}}}), do: "general"
  defp settings_tab(%{params: %{query: %{"tab" => tab}}}) when tab in ["general", "workflow", "telegram", "runtime"], do: tab
  defp settings_tab(_assigns), do: "general"

  defp workflow_settings_tab(true), do: "projects"
  defp workflow_settings_tab(false), do: "workflow"

  defp workflow_settings_url(base, true), do: path(base, "settings", %{tab: "projects"})
  defp workflow_settings_url(base, false), do: path(base, "settings", %{tab: "workflow"}) <> "#workflow-settings-heading"

  defp workflow_token(nil), do: nil
  defp workflow_token(_view), do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  defp mode(value, permitted), do: if(value in permitted, do: value)
  defp bounded(value, max \\ 180)
  defp bounded(value, max) when is_binary(value) and byte_size(value) <= max and value != "", do: value
  defp bounded(_, _), do: nil
  defp nil_if_empty(""), do: nil
  defp nil_if_empty(value), do: value
  defp controls_enabled?, do: Endpoint.config(:operator_controls_enabled) == true
  defp writable?(socket), do: socket.assigns.writable && controls_enabled?()
  defp provider_scope(id) when is_binary(id), do: id
  defp provider_scope(_scope), do: nil
  defp orchestrator, do: Endpoint.config(:orchestrator) || Orchestrator
  defp history_server, do: Endpoint.config(:run_history) || RunHistory
end
