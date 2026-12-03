defmodule SymphonyElixirWeb.OperatorPanel do
  @moduledoc """
  Operator controls and durable issue checkpoints alongside live runtime activity.
  """

  use Phoenix.LiveComponent

  import SymphonyElixirWeb.DashboardComponents, only: [button: 1, badge: 1, issue_views: 1, metric_icon: 1]

  alias Phoenix.LiveView.JS
  alias SymphonyElixir.{Config, ManagedProject, OperatorBoard, OperatorOperations, OperatorScope, OperatorTelegram}
  alias SymphonyElixir.{OperatorVerification, Orchestrator, RunHistory}
  alias SymphonyElixirWeb.Endpoint

  @unconfirmed_action "The runtime could not confirm the action. Review the current state before trying again."
  @no_host_verifier "Add a host verification command to this project's profile to run browser tests here."

  @impl true
  def mount(socket) do
    socket = attach_hook(socket, :legacy_operator_scope, :handle_event, &admit_scope/3)

    {:ok,
     assign(socket,
       id: "operator-panel",
       scope_id: OperatorScope.observation_id(),
       filter: "attention",
       search: "",
       selected_id: nil,
       drawer_open: false,
       notice: nil,
       inspection: nil,
       history_run_id: nil,
       history_kind: "",
       history_limit: 50,
       history_issue_id: nil,
       history_open: false
     )}
  end

  @impl true
  def update(assigns, socket) do
    {open_history_id, assigns} = Map.pop(assigns, :open_history_id)
    socket = assign(socket, assigns)

    socket =
      socket
      |> assign(:telegram, telegram_snapshot(socket))
      |> request_history(open_history_id)
      |> select_issue()
      |> load_history()

    {:ok, socket}
  end

  defp admit_scope(_event, _params, socket) do
    scope = socket.assigns.scope_id

    if scope != nil and scope == OperatorScope.observation_id() do
      {:cont, socket}
    else
      send(self(), :observability_updated)
      {:halt, socket}
    end
  end

  @impl true
  def handle_event("select", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.queue, &(&1.id == id)) do
      nil ->
        {:noreply, assign(socket, :notice, "Issue is no longer on this board. Refresh first.")}

      item ->
        drawer_open = socket.assigns.filter != "attention"
        socket = assign(socket, selected: item, selected_id: id, drawer_open: drawer_open)
        {:noreply, socket |> assign(inspection: nil, notice: nil, history_open: false) |> load_history()}
    end
  end

  def handle_event("filter", %{"filter" => filter}, socket) when filter in ["attention", "all", "board"] do
    {:noreply, socket |> assign(filter: filter, search: "", drawer_open: false) |> select_issue() |> load_history()}
  end

  def handle_event("search", %{"search" => search}, %{assigns: %{filter: "all"}} = socket) when is_binary(search) do
    {:noreply, socket |> assign(:search, String.slice(search, 0, 120)) |> select_issue() |> load_history()}
  end

  def handle_event("history_run", %{"run_id" => id}, socket) do
    if Enum.any?(socket.assigns.history_sessions, &(&1.id == id)) do
      {:noreply, socket |> assign(history_run_id: id, history_limit: 50) |> load_history()}
    else
      {:noreply, assign(socket, :notice, "This session is no longer available in saved history.")}
    end
  end

  def handle_event("history_kind", %{"kind" => kind}, socket)
      when kind in ["", "message", "checkpoint", "command", "tool", "error", "lifecycle"] do
    {:noreply, socket |> assign(history_kind: kind, history_limit: 50) |> load_history()}
  end

  def handle_event("history_older", _params, socket) do
    {:noreply, socket |> assign(:history_limit, min(socket.assigns.history_limit + 50, 1_000)) |> load_history()}
  end

  def handle_event("close_issue", _params, socket), do: {:noreply, assign(socket, :drawer_open, false)}

  def handle_event("intake", %{"action" => action}, socket) when action in ["pause", "continue_intake"] do
    action = if action == "pause", do: :pause, else: :resume_intake
    report_control(socket, operate(socket, action, %{}), "Intake setting saved. Current runs continue.")
  end

  def handle_event("stop_attempt", %{"id" => id, "attempt" => attempt}, socket) do
    result = operate(socket, :stop_attempt, %{"issue_id" => id, "attempt_id" => attempt})

    report_control(socket, result, "Run stopped. Intake is paused and saved workspace files are preserved.")
  end

  def handle_event("stop", %{"identifier" => identifier, "started-at" => started_at}, socket) do
    report_control(
      socket,
      stop_by_started_at(socket, %{"identifier" => identifier, "started_at" => started_at}),
      "Run stopped. Intake is paused and saved workspace files are preserved."
    )
  end

  def handle_event("refresh", _params, socket) do
    OperatorBoard.refresh()
    {:noreply, socket}
  end

  def handle_event("telegram_setup", %{"telegram" => %{"token" => token}}, socket) do
    result =
      if controls_enabled?(),
        do: OperatorTelegram.setup(OperatorTelegram, token, socket.assigns.scope_id),
        else: {:error, :controls_disabled}

    message =
      if result == :ok,
        do: "Bot validated. Open the private pairing link below and press Start in Telegram within 15 minutes.",
        else: "Telegram setup failed. Check the bot token, private file permissions, and network access. An existing connection is never replaced automatically."

    telegram_notice(socket, message)
  end

  def handle_event("telegram_renew", _params, socket) do
    result =
      if controls_enabled?(),
        do: OperatorTelegram.renew_pairing(OperatorTelegram, socket.assigns.scope_id),
        else: {:error, :controls_disabled}

    notice =
      if result == :ok,
        do: "New private pairing link generated. The previous link has expired.",
        else: "Pairing could not be renewed. Inspect the local Telegram setup."

    telegram_notice(socket, notice)
  end

  def handle_event("telegram_test", _params, socket) do
    result =
      if controls_enabled?() and Config.settings!().tracker.kind != "memory",
        do: OperatorTelegram.test_question(OperatorTelegram, socket.assigns.scope_id),
        else: {:error, :controls_disabled}

    notice =
      if result == :ok,
        do: "Test question sent. Tap Option 1 or Option 2 in Telegram to see the result here.",
        else: "The test question could not be sent. Check the Telegram connection."

    telegram_notice(socket, notice)
  end

  def handle_event("verify", %{"id" => id}, %{assigns: %{selected: %{id: id} = item}} = socket) do
    result = operate(socket, :verify, %{"issue_id" => item.id, "revision" => item.revision})

    notice =
      case result do
        :ok -> "Host E2E verification started. Its receipt will appear here; this does not waive other gates."
        {:error, :host_verification_unconfigured} -> @no_host_verifier
        {:error, :operator_call_unconfirmed} -> @unconfirmed_action
        _ -> "Pause intake and stop active runs before starting a host verification."
      end

    {:noreply, assign(socket, :notice, notice)}
  end

  def handle_event(
        "instruction",
        %{"instruction" => %{"id" => id, "text" => text}},
        %{assigns: %{selected: %{id: id} = item}} = socket
      ) do
    report_control(
      socket,
      operate(socket, :save_instruction, %{"issue_id" => item.id, "text" => text}),
      "Instruction saved for this issue's next turn or resume."
    )
  end

  def handle_event(
        "resume",
        %{"resume" => %{"id" => id, "note" => note, "resolved" => "true"}},
        %{assigns: %{selected: %{id: id} = item, board: %{error: nil}}} = socket
      ) do
    result = operate(socket, :return_to_todo, %{"issue_id" => item.id, "revision" => item.revision, "note" => note})

    notice =
      case result do
        :ok -> "Issue returned to Todo with your instruction. Paused intake remains paused."
        {:error, reason} when reason in [:operator_call_unconfirmed, :resume_unconfirmed] -> @unconfirmed_action
        _ -> "Resume was refused. Refresh and check the issue, blocker, and workspace."
      end

    {:noreply, assign(socket, :notice, notice)}
  end

  def handle_event("resume", _params, socket) do
    {:noreply, assign(socket, :notice, "Confirm the blocker is resolved and explain what changed before resuming.")}
  end

  def handle_event(
        "requeue_review",
        %{"resume" => %{"id" => id, "held_at" => held_at, "revision" => revision, "resolved" => "true"} = params},
        %{assigns: %{selected: %{id: id, revision: revision} = item, board: %{error: nil}}} = socket
      ) do
    target = %{"issue_id" => item.id, "revision" => revision, "hold_id" => held_at, "note" => Map.get(params, "note", "")}
    result = operate(socket, :requeue_hold, target)

    notice =
      case result do
        {:ok, %{paused: true}} -> "Another run is queued. Resume intake to let it start."
        {:ok, _} -> "Another run is queued."
        {:error, :operator_call_unconfirmed} -> @unconfirmed_action
        _ -> "The run could not be queued. Refresh the issue and review the saved work."
      end

    {:noreply, assign(socket, :notice, notice)}
  end

  def handle_event("requeue_review", _params, socket) do
    {:noreply, assign(socket, :notice, "Confirm that you reviewed the saved work before queuing another run.")}
  end

  def handle_event("changes", _params, %{assigns: %{selected: item}} = socket) when not is_nil(item) do
    {:noreply, assign(socket, :inspection, %{name: "Saved workspace changes", content: OperatorBoard.changes(item)})}
  end

  def handle_event("artifact", %{"name" => name}, %{assigns: %{selected: item}} = socket) when not is_nil(item) do
    case OperatorBoard.artifact(item, item.workpad, name) do
      {:ok, content} ->
        {:noreply, assign(socket, :inspection, %{name: name, content: content})}

      {:error, _} ->
        {:noreply, assign(socket, :notice, "This artifact is unavailable or outside the registered folder.")}
    end
  end

  def handle_event(event, _params, socket) when event in ["verify", "instruction", "select"] do
    {:noreply, assign(socket, :notice, "Select the current issue and try again.")}
  end

  defp select_issue(socket) do
    %{board: board, payload: payload, filter: filter, selected_id: id} = socket.assigns
    attention = Enum.filter(board.issues, &needs_attention?(&1, payload.operator.holds))
    queue = visible_issues(filter, attention, board.issues, socket.assigns.search)
    selected = Enum.find(queue, &(&1.id == id)) || List.first(queue)
    selected_id = selected && selected.id
    inspection = if selected_id == id, do: socket.assigns.inspection

    socket
    |> assign(attention: attention, queue: queue, selected: selected)
    |> assign(selected_id: selected_id, inspection: inspection)
    |> assign(:drawer_open, selected_id == id && socket.assigns.drawer_open)
  end

  defp request_history(socket, nil), do: socket

  defp request_history(socket, id) do
    assign(socket, filter: "all", search: "", selected_id: id, drawer_open: true, history_open: true)
  end

  defp load_history(socket) do
    selected = socket.assigns.selected
    socket = reset_history_issue(socket, selected)

    sessions = RunHistory.sessions(if(selected, do: selected.identifier, else: ""), history_server())
    rows = Enum.filter(sessions.sessions, &(&1.issue_id == socket.assigns.selected_id))
    live_run = Enum.find(rows, &(&1.status == "running"))
    selected_run = Enum.find(rows, &(&1.id == socket.assigns.history_run_id)) || live_run || List.first(rows)
    run_id = selected_run && selected_run.id
    limit = if run_id == socket.assigns.history_run_id, do: socket.assigns.history_limit, else: 50

    page =
      if run_id,
        do: history_page(run_id, socket.assigns.history_kind, limit),
        else: %{events: [], next_before: nil, truncated: false, error: nil}

    assign(socket,
      history_sessions: rows,
      history_run: selected_run,
      history_run_id: run_id,
      history_limit: limit,
      history_events: page.events,
      history_more: page.next_before != nil and limit < 1_000,
      history_truncated: page.truncated,
      history_error: sessions.error || page.error,
      history_retention: sessions.retention,
      history_latest: latest_history_event(live_run)
    )
  end

  defp reset_history_issue(socket, selected) do
    issue_id = selected && selected.id

    if socket.assigns.history_issue_id == issue_id,
      do: socket,
      else: assign(socket, history_issue_id: issue_id, history_run_id: nil, history_kind: "", history_limit: 50)
  end

  defp latest_history_event(nil), do: nil
  defp latest_history_event(run), do: RunHistory.events(run.id, [limit: 1], history_server()).events |> List.first()

  defp history_page(run_id, kind, limit, before \\ nil, events \\ []) do
    page = RunHistory.events(run_id, [kind: kind, limit: min(limit, 200), before: before], history_server())
    collected = events ++ page.events

    if page.error == nil and page.next_before != nil and length(page.events) < limit and page.events != [] do
      history_page(run_id, kind, limit - length(page.events), page.next_before, collected)
    else
      %{page | events: collected}
    end
  end

  defp history_server, do: Endpoint.config(:run_history) || RunHistory

  defp visible_issues("attention", attention, _issues, _search), do: attention
  defp visible_issues("board", _attention, issues, _search), do: issues

  defp visible_issues("all", _attention, issues, search) do
    query = search |> String.trim() |> String.downcase()
    Enum.filter(issues, &String.contains?(String.downcase("#{&1.identifier} #{&1.title}"), query))
  end

  defp needs_attention?(item, holds), do: item.attention or Map.has_key?(holds, item.id)

  defp report_control(socket, {:ok, _}, message), do: {:noreply, assign(socket, :notice, message)}

  defp report_control(socket, {:error, :operator_call_unconfirmed}, _message),
    do: {:noreply, assign(socket, :notice, @unconfirmed_action)}

  defp report_control(socket, {:error, _}, _message),
    do: {:noreply, assign(socket, :notice, "Action could not be saved. The runtime setting was not changed.")}

  defp orchestrator, do: Endpoint.config(:orchestrator) || Orchestrator

  defp controls_enabled?, do: Endpoint.config(:operator_controls_enabled) == true

  defp operate(socket, action, params), do: OperatorOperations.browser(action, params, orchestrator(), provider_scope(socket))

  defp provider_scope(%{assigns: %{scope_id: scope}}) when is_binary(scope), do: scope
  defp provider_scope(_socket), do: nil

  defp stop_by_started_at(socket, params) do
    if controls_enabled?() do
      scope = provider_scope(socket)
      params = if scope, do: Map.put(params, "expected_scope", scope), else: params
      Orchestrator.operator_control(orchestrator(), :stop, params)
    else
      {:error, :controls_disabled}
    end
  end

  defp telegram_notice(socket, notice) do
    {:noreply, assign(socket, notice: notice, telegram: telegram_snapshot(socket))}
  end

  defp telegram_snapshot(socket), do: OperatorTelegram.snapshot(OperatorTelegram, socket.assigns.scope_id)

  @impl true
  def render(assigns) do
    selected = assigns.selected
    running = Enum.filter(assigns.payload.running, &(&1.issue_id == assigns.selected_id))
    action_reason = unavailable_reason(assigns)
    host_reason = if OperatorVerification.available?(), do: nil, else: @no_host_verifier
    hold = Map.get(assigns.payload.operator.holds, assigns.selected_id)
    review_token = if assigns.project_profile, do: OperatorBoard.review_token(hold)
    review_hold = is_binary(review_token)
    awaiting_review = match?(%{"reason" => "awaiting_review"}, hold)
    queue_review = Map.get(assigns.payload, :queue_review, %{status: "disabled", message: "Backlog review is not enabled."})
    backlog_disabled = assigns.project_profile && queue_review.status == "disabled"

    resolve_reason =
      if review_hold do
        review_reason(assigns, selected, running)
      else
        resolve_reason(selected, action_reason)
      end

    assigns =
      assign(assigns,
        managed: ManagedProject.managed?(),
        preview: Config.settings!().tracker.kind == "memory",
        running: running,
        milestones: OperatorBoard.milestones(assigns.board.issues),
        progress: OperatorBoard.progress(assigns.board.issues),
        queue_review: queue_review,
        backlog_disabled: backlog_disabled,
        awaiting_review: awaiting_review,
        review_token: review_token,
        host_reason: host_reason,
        verification_reason: host_reason || action_reason,
        hold: hold,
        review_hold: review_hold,
        resolve_reason: resolve_reason,
        check_is_next: selected && selected.host_receipt_required && (host_reason != nil || !passed?(selected)),
        verify_status: verification_status(selected, assigns.board, host_reason)
      )

    ~H"""
    <section id={@id} class="operator-panel" aria-labelledby="issues-heading">
      <div :if={@managed} class="intake-bar">
        <p>Use the Software Factory dashboard for intake and shared settings.</p>
        <a class="button" href="/">Open dashboard</a>
      </div>
      <div :if={!@managed} class="intake-bar">
        <div class="intake-copy">
          <.badge tone={if @payload.operator.paused, do: "attention", else: "positive"}>
            {if @payload.operator.paused, do: "Intake paused", else: "Intake enabled"}
          </.badge>
          <p class="muted">
            {cond do
              @payload.operator.paused -> "New issues and retries are paused."
              @backlog_disabled -> "Ready issues can start."
              true -> "Ready issues can start. PM reviews Backlog when the queue is empty."
            end}
          </p>
        </div>
        <.button :if={!@payload.operator.paused} phx-click="intake" phx-value-action="pause" phx-target={@myself}>
          Pause intake
        </.button>
        <.button :if={@payload.operator.paused} phx-click="intake" phx-value-action="continue_intake" phx-target={@myself}
          disabled={@payload.operator.error != nil || @board.error != nil || @board.updated_at == nil || Map.get(@board, :verifying, false)}
          data-confirm={if @backlog_disabled, do: "Resume intake? Ready Todo issues can start. Held issues stay held.", else: "Resume intake? Ready Todo issues can start, and PM may review Backlog when the queue is empty. Held issues stay held."}>
          Resume intake
        </.button>
      </div>

      <div class="overview">
        <dl class="overview-counts">
          <div><dt>Needs attention</dt><dd>{length(@attention)}</dd><.metric_icon name="attention" /></div>
          <div><dt>Running</dt><dd>{@payload.counts.running}</dd><.metric_icon name="running" /></div>
          <div><dt>Retrying</dt><dd>{@payload.counts.retrying}</dd><.metric_icon name="retry" /></div>
          <div :if={map_size(@payload.operator.holds) > 0}><dt>Held</dt><dd>{map_size(@payload.operator.holds)}</dd><.metric_icon name="held" /></div>
        </dl>
        <details :if={!@managed} class="disclosure telegram-settings" id="telegram-settings" phx-mounted={JS.ignore_attributes("open")}>
          <summary>
            <span>Telegram</span>
            <.badge tone={if @telegram.status == "connected" && !@telegram.error, do: "positive", else: "neutral"}>
              {if @preview, do: "Preview only", else: telegram_label(@telegram)}
            </.badge>
          </summary>
          <div :if={@preview} class="disclosure-body">
            <p>This preview uses sample issues. Your saved Telegram connection belongs to the live factory.</p>
            <p>Open the live dashboard to check Telegram. No token is needed here.</p>
          </div>
          <div :if={!@preview} class="disclosure-body">
            <p :if={@telegram.status == "connected"}>
              Send <strong>/progress</strong> to see current work or <strong>/help</strong> to see every command.
            </p>
            <.button :if={@telegram.status == "connected"} variant="quiet" id="telegram-test-question"
              phx-click="telegram_test" phx-target={@myself} phx-disable-with="Sending test…">
              Send test question
            </.button>
            <p :if={Map.get(@telegram, :last_test)} class="meta telegram-last-test" aria-live="polite">
              Test question: <strong>{telegram_test_label(@telegram.last_test.status)}</strong>
              · <time id="telegram-test-time" phx-hook="LocalTime" datetime={@telegram.last_test.at}>{timestamp(@telegram.last_test.at)}</time>
            </p>
            <p :if={@telegram.status != "connected"}>
              In Telegram, create a dedicated bot with <strong>@BotFather → /newbot</strong>. Connect it here to receive blockers and approvals in your private chat.
            </p>
            <p :if={@telegram.error} class="notice notice--error" role="alert">{@telegram.error}</p>
            <form :if={@telegram.status == "not connected"} phx-submit="telegram_setup" phx-target={@myself} class="field-stack" phx-auto-recover="ignore">
              <label for="telegram-token">Bot token</label>
              <input id="telegram-token" name="telegram[token]" type="password" autocomplete="off" required />
              <.button type="submit" variant="primary" phx-disable-with="Connecting…">Connect dedicated bot</.button>
            </form>
            <p :if={@telegram.pairing_url}>
              <a href={@telegram.pairing_url} target="_blank" rel="noopener noreferrer">Pair my private Telegram chat</a> and press Start.
            </p>
            <.button :if={@telegram.pairing_url} phx-click="telegram_renew" phx-target={@myself}>Generate a new pairing link</.button>
            <.button id="operator-notifications" variant="quiet" phx-hook="OperatorNotifications"
              data-attention={Jason.encode!(Enum.map(@attention, &%{id: &1.id, identifier: &1.identifier, revision: &1.revision}))}>
              Enable browser alerts
            </.button>
          </div>
        </details>
      </div>

      <p :if={@payload.operator.error} class="notice notice--error" role="alert">
        Operator state could not be loaded. Intake stays paused until its private state file is repaired.
      </p>
      <p :if={@board.error} class="notice notice--error" role="alert">{@board.error}</p>
      <p :if={@notice && !@drawer_open} class="notice" role="status">{@notice}</p>

      <div class="issues-heading">
        <div class="issues-title"><h2 id="issues-heading">Issues</h2><p :if={@board.updated_at} class="meta muted">{@progress.done} of {@progress.total} issues done</p></div>
        <div class="board-tools">
          <span class={if @queue_review.status in ["reviewing", "error"], do: "review-status-slot", else: "visually-hidden"} aria-live="polite">
            <.button :if={@queue_review.status in ["reviewing", "error"]} variant="quiet"
              phx-click={JS.set_attribute({"open", ""}, to: "#project-milestones") |> JS.focus(to: "#backlog-review-details")}
              aria-controls="project-milestones" title="Open backlog review details">
              {if @queue_review.status == "reviewing", do: "Backlog review running", else: "Backlog review failed"}
            </.button>
          </span>
          <p :if={@board.updated_at && @queue_review.status not in ["reviewing", "error"]} class="muted meta">
            Linear checked <time id="operator-linear-checked" phx-hook="LocalTime" datetime={@board.updated_at} title={@board.updated_at}>{timestamp(@board.updated_at)}</time>
          </p>
          <.button variant="quiet" phx-click="refresh" phx-target={@myself} disabled={@board.refreshing}>Refresh board</.button>
        </div>
      </div>

      <.issue_views view={@filter} attention_count={length(@attention)} issue_count={length(@board.issues)} target={@myself}>
        <:rail :if={@filter == "attention" && @queue != []}>
          <nav class="issue-list" aria-label="Issues that need attention">
            <.issue_row :for={item <- @queue} item={item} selected_id={@selected_id} payload={@payload} target={@myself} />
          </nav>
          <form class="issue-picker field-stack" phx-change="select" phx-target={@myself}>
            <label for="operator-issue-select">Selected issue</label>
            <select name="id" id="operator-issue-select">
              <option :for={item <- @queue} value={item.id} selected={item.id == @selected_id}>
                {item.identifier} · {item.title}
              </option>
            </select>
          </form>
        </:rail>

        <form :if={@filter == "all"} class="field-stack table-search" phx-change="search" phx-target={@myself}>
          <label for="issue-search">Search issues</label>
          <input id="issue-search" type="search" name="search" value={@search} placeholder="Issue ID or title" maxlength="120" phx-debounce="150" />
        </form>

        <p :if={@queue == []} class="queue-empty muted" role="status">{queue_empty(@board, @filter, @search)}</p>

        <div :if={@filter == "all" && @queue != []} class="issue-table-wrap" role="region" aria-label="All project issues" tabindex="0">
          <table class="issue-table">
            <thead><tr><th scope="col">Issue</th><th scope="col">Linear status</th><th scope="col">Progress</th><th scope="col">Milestone</th></tr></thead>
            <tbody>
              <tr :for={item <- @queue}>
                <td>
                  <button type="button" class="table-issue" phx-click="select" phx-value-id={item.id} phx-target={@myself} aria-haspopup="dialog">
                    <span class="mono meta">{item.identifier}</span>
                    <span>{item.title}</span>
                  </button>
                </td>
                <td><.badge>{item.state}</.badge></td>
                <td>
                  <.badge :if={issue_tone(item, @payload) != "neutral"} tone={issue_tone(item, @payload)}>{issue_status(item, @payload)}</.badge>
                  <p class="meta muted">{if terminal_issue?(item), do: "#{item.state} in Linear", else: item.stage || "No checkpoint yet"}</p>
                  <time :if={item.workpad_updated_at} id={"table-activity-#{item.id}"} class="meta muted" phx-hook="LocalTime" datetime={item.workpad_updated_at}>{timestamp(item.workpad_updated_at)}</time>
                </td>
                <td class="meta muted">{if Map.get(item, :milestone), do: item.milestone.name, else: "Unassigned"}</td>
              </tr>
            </tbody>
          </table>
        </div>

        <div :if={@filter == "board" && @board.issues != []} class="board-columns" role="region" aria-label="Board by Linear status" tabindex="0">
          <section :for={{state, items} <- board_lanes(@queue)} class="board-lane" aria-label={state}>
            <h3>{state} <.badge>{length(items)}</.badge></h3>
            <p :if={items == []} class="meta muted">No issues</p>
            <div :if={items != []} class="lane-cards">
              <.issue_row :for={item <- items} item={item} selected_id={@selected_id} payload={@payload} target={@myself} drawer={true} />
            </div>
          </section>
        </div>
        <p class="visually-hidden" aria-live="polite">
          {if @selected && @filter == "attention", do: "#{@selected.identifier} selected."}
        </p>

        <.issue_detail :if={@selected && @filter == "attention"} {assigns} />
      </.issue_views>

      <.project_tracking {assigns} />

      <dialog :if={@selected && @drawer_open} class="issue-drawer" id="issue-drawer" phx-hook="IssueDrawer" phx-mounted={JS.ignore_attributes("open")} aria-labelledby="selected-issue-title">
        <div class="drawer-top">
          <span>Issue details</span>
          <.button variant="quiet" phx-click="close_issue" phx-target={@myself} data-drawer-close="true">Close details</.button>
        </div>
        <p :if={@notice} class="notice" role="status">{@notice}</p>
        <.issue_detail {assigns} />
      </dialog>
    </section>
    """
  end

  defp project_tracking(assigns) do
    ~H"""
      <details class="disclosure project-tracking" id="project-milestones" phx-mounted={JS.ignore_attributes("open")}>
        <summary>Milestones <span class="meta muted">{length(@milestones)} outcomes</span></summary>
        <div class="disclosure-body">
          <p :if={@board.updated_at && @queue_review.status in ["reviewing", "error"]} class="meta muted">
            Linear checked <time id="operator-linear-checked" phx-hook="LocalTime" datetime={@board.updated_at} title={@board.updated_at}>{timestamp(@board.updated_at)}</time>
          </p>
          <p class="meta muted">Progress uses current Linear issue status. Canceled and duplicate issues are excluded.</p>
          <p :if={@milestones == []} class="muted">No milestones have assigned issues yet.</p>
          <ul :if={@milestones != []} class="milestone-list">
            <li :for={milestone <- @milestones}>
              <div class="activity-heading"><strong>{milestone.name}</strong><span class="meta numeric">{milestone.done} of {milestone.total} assigned issues done</span></div>
              <progress max={max(milestone.total, 1)} value={milestone.done} aria-label={"#{milestone.name}: #{milestone.done} of #{milestone.total} assigned issues done"}></progress>
              <p :if={milestone.target_date} class="meta muted">Target {milestone.target_date}</p>
            </li>
          </ul>
          <p :if={@progress.unassigned > 0} class="meta muted">{@progress.unassigned} issues are not assigned to a milestone.</p>
          <div class="queue-review" id="backlog-review-details" tabindex="-1" aria-label="Backlog review">
            <div class="activity-heading"><h4>Backlog review · PM + Staff</h4><.badge tone={queue_review_tone(@queue_review.status)}>{queue_review_label(@queue_review.status)}</.badge></div>
            <p>{@queue_review.message}</p>
            <p :if={Map.get(@queue_review, :selected)} class="meta">Selected {@queue_review.selected}</p>
            <p :if={Map.get(@queue_review, :next_review_at)} class="meta muted">Next review after <time id="queue-review-next" phx-hook="LocalTime" datetime={@queue_review.next_review_at}>{timestamp(@queue_review.next_review_at)}</time></p>
          </div>
        </div>
      </details>
    """
  end

  defp issue_row(assigns) do
    assigns = assign_new(assigns, :drawer, fn -> false end)

    ~H"""
    <button type="button" class="issue-row" phx-click="select" phx-value-id={@item.id} phx-target={@target}
      aria-pressed={if !@drawer, do: to_string(@item.id == @selected_id)} aria-haspopup={if @drawer, do: "dialog"}>
      <span class="issue-row-meta">
        <strong class="mono">{@item.identifier}</strong>
        <.badge tone={issue_tone(@item, @payload)}>{issue_status(@item, @payload)}</.badge>
      </span>
      <span>{@item.title}</span>
      <span :if={@item.stage && !terminal_issue?(@item)} class="meta muted issue-row-stage">{@item.stage}</span>
      <span :if={Map.get(@item, :milestone)} class="meta muted">{@item.milestone.name}</span>
      <span :if={Map.get(@item, :priority, 0) > 0} class="meta muted">{priority_label(@item.priority)} priority</span>
    </button>
    """
  end

  defp issue_detail(assigns) do
    ~H"""
    <article :if={@selected} class="issue-detail" id={"operator-issue-#{@selected.id}"} aria-labelledby="selected-issue-title">
      <header class="issue-detail-header">
        <div class="issue-detail-meta">
          <span class="mono">{@selected.identifier}</span>
          <.badge>{@selected.state}</.badge>
          <.badge :if={Map.get(@selected, :priority, 0) > 0}>{priority_label(@selected.priority)} priority</.badge>
          <.badge :if={@hold} tone="attention">{if @awaiting_review, do: "Awaiting review", else: "Held"}</.badge>
        </div>
        <h3 id="selected-issue-title">{@selected.title}</h3>
        <a :if={@selected.url} class="meta" href={@selected.url} target="_blank" rel="noopener noreferrer">Open in Linear</a>
      </header>

      <p :if={Map.get(@selected, :milestone)} class="issue-milestone meta"><strong>Milestone</strong> {@selected.milestone.name}</p>

      <section class="decision-panel" aria-label="Issue checkpoint">
        <div>
          <h4>{if @selected.attention, do: "Saved blocker", else: "Saved checkpoint"}</h4>
          <p :if={!@review_hold || @selected.stage || @selected.host_receipt_required}>{checkpoint_summary(@selected)}</p>
          <p :if={@selected.next_action && !@selected.host_receipt_required && !terminal_issue?(@selected)} class="muted checkpoint-next-action"><strong>Next action:</strong> {next_action_summary(@selected.next_action)}</p>
          <p :if={@selected.state == "Todo" && @payload.operator.paused && !@hold} class="muted">
            This issue is queued in Todo. Symphony starts it after its dependencies are resolved and intake is enabled.
          </p>
          <p :if={@hold && !@awaiting_review} class="muted">
            {if @selected.workspace, do: "The run was stopped. The issue workspace is available for recovery.", else: "The run was stopped."}
          </p>
        </div>

        <div :if={@selected.host_receipt_required || @verify_status != nil} class="receipt-line" aria-live="polite">
          <strong>Browser tests on this Mac</strong>
          <.badge tone={elem(@verify_status || {"Not run", "neutral"}, 1)}>{elem(@verify_status || {"Not run", "neutral"}, 0)}</.badge>
          <time :if={@selected.verification && @verify_status != {"Running", "info"}} class="meta muted" id={"host-e2e-time-#{@selected.id}"} phx-hook="LocalTime"
            datetime={@selected.verification["finished_at"]} title={@selected.verification["finished_at"]}>
            {timestamp(@selected.verification["finished_at"])}
          </time>
        </div>
        <p :if={@awaiting_review} class="muted">{if @hold["recovered"] == true, do: "Review the saved changes and session history to determine how the last run ended.", else: "The run finished. Review the saved changes and session history before running it again."}</p>
        <p :if={@selected.comments_incomplete} class="notice notice--error" role="alert">
          Linear returned an incomplete workpad. Inspect Linear before making a decision.
        </p>
        <p :if={Map.get(@board, :verification_error) == @selected.id} class="notice notice--error" role="alert">
          Host E2E could not save a result. Check the workspace and runtime.
        </p>

        <div :if={@check_is_next} class="decision-action">
          <.button variant="primary" phx-click="verify" phx-value-id={@selected.id} phx-target={@myself}
            disabled={@verification_reason != nil || @selected.workspace == nil} aria-describedby="host-check-reason"
            data-confirm="Run this issue's existing E2E suite on this Mac?">
            {if @verify_status == {"Running", "info"}, do: "Running E2E…", else: "Run E2E on this Mac"}
          </.button>
          <p class="muted meta" id="host-check-reason">
            {@verification_reason || if(@selected.workspace, do: "A current pass is required to return this issue to Todo.", else: "This issue has no local workspace.")}
          </p>
        </div>

        <details :if={needs_attention?(@selected, @payload.operator.holds) && !@check_is_next} class="disclosure return-form"
          id={"issue-return-#{@selected.id}"} phx-mounted={JS.ignore_attributes("open")}>
          <summary>{if @review_hold, do: "Review another run", else: "Review return to Todo"}</summary>
          <form id={"return-to-todo-#{@selected.id}"} phx-submit={if @review_hold, do: "requeue_review", else: "resume"} phx-target={@myself} class="field-stack disclosure-body">
            <input type="hidden" name="resume[id]" value={@selected.id} />
            <input :if={@review_hold} type="hidden" name="resume[held_at]" value={@review_token} />
            <input :if={@review_hold} type="hidden" name="resume[revision]" value={@selected.revision} />
            <p :if={@resolve_reason || !@review_hold} class="muted" id="return-help">{@resolve_reason || "Codex can continue after the issue is in Todo and intake is on."}</p>
            <label for="resume-note">{if @review_hold, do: "Instruction for the next run", else: "What did you resolve or decide?"}</label>
            <textarea id="resume-note" name="resume[note]" rows="3" maxlength="8000" required={!@review_hold}>{suggested_resolution(@selected)}</textarea>
            <label class="checkbox-label">
              <input name="resume[resolved]" type="checkbox" value="true" required />
              <span>{if @review_hold, do: "I reviewed the saved work and want to queue another run.", else: "I resolved the blocker and want this issue to return to Todo."}</span>
            </label>
            <.button type="submit" variant="primary" disabled={@resolve_reason != nil} aria-describedby={if @resolve_reason || !@review_hold, do: "return-help"} phx-disable-with="Saving…">
              {if @review_hold, do: "Queue another run", else: "Return to Todo"}
            </.button>
          </form>
        </details>

        <details :if={!terminal_issue?(@selected) && (@selected.blocker || @selected.next_action)} class="disclosure" id={"issue-blocker-#{@selected.id}"} phx-mounted={JS.ignore_attributes("open")}>
          <summary>{if @selected.attention, do: "Blocker details", else: "Checkpoint details"}</summary>
          <div class="disclosure-body">
            <p class="muted">{@selected.stage}</p>
            <pre :if={@selected.blocker} class="code-panel">{@selected.blocker}</pre>
            <div :if={@selected.next_action} class="saved-next-action"><h4>Saved next action</h4><p>{@selected.next_action}</p></div>
          </div>
        </details>
      </section>

      <section :for={run <- @running} class="activity-panel" aria-label="Current run">
        <div class="activity-heading"><h4>Current run</h4><.badge tone="info">Running</.badge></div>
        <p>{latest_activity(@history_latest, run)}</p>
        <p :if={run.last_event_at} class="meta muted">
          Last event <time id={"last-event-time-#{run.issue_id}"} phx-hook="LocalTime" datetime={run.last_event_at}>{timestamp(run.last_event_at)}</time>
        </p>
        <.button variant="danger" phx-click={if run[:attempt_id], do: "stop_attempt", else: "stop"} phx-value-identifier={run.issue_identifier} phx-target={@myself}
          phx-value-started-at={run.started_at} phx-value-id={run.issue_id} phx-value-attempt={run[:attempt_id]}
          data-confirm="Stop this run? Saved workspace files are kept. Intake will be paused.">
          Stop current run
        </.button>
      </section>

      <section class="evidence-list" aria-label="Issue evidence and controls">
        <.session_history {assigns} />
        <details :if={Map.get(@selected, :dependencies, []) != [] || Map.get(@selected, :dependencies_incomplete, false)}
          class="disclosure" id={"issue-dependencies-#{@selected.id}"} phx-mounted={JS.ignore_attributes("open")}>
          <summary>Dependencies <span class="meta muted">{length(Map.get(@selected, :dependencies, []))}</span></summary>
          <div class="disclosure-body">
            <ul class="dependency-list">
              <li :for={dependency <- Map.get(@selected, :dependencies, [])}>
                <a :if={dependency.url} href={dependency.url} target="_blank" rel="noopener noreferrer">{dependency.identifier}</a>
                <span :if={!dependency.url}>{dependency.identifier}</span>
                <.badge>{dependency.state || "Unknown"}</.badge>
              </li>
            </ul>
            <p :if={Map.get(@selected, :dependencies_incomplete, false)} class="notice">More dependencies exist. Open Linear for the full list.</p>
          </div>
        </details>
        <details :if={@selected.workspace && (!@check_is_next || @selected.verification)} class="disclosure"
          id={"issue-verification-#{@selected.id}"} phx-mounted={JS.ignore_attributes("open")}>
          <summary>{if @selected.verification, do: "Verification output", else: "Host E2E"}</summary>
          <div class="disclosure-body">
            <p :if={@selected.verification} class="meta muted">Source SHA-256 <code>{@selected.verification["source_sha256"]}</code></p>
            <pre :if={@selected.verification} class="code-panel">{@selected.verification["output"]}</pre>
            <p :if={!@host_reason} class="muted">Runs the issue workspace's existing browser tests on this Mac.</p>
            <.button :if={!@check_is_next || (@host_reason && @selected.verification)} phx-click="verify" phx-value-id={@selected.id} phx-target={@myself}
              disabled={@verification_reason != nil} aria-describedby="optional-host-check-help"
              data-confirm="Run this issue's existing E2E suite on this Mac?">
              {if @selected.verification, do: "Rerun E2E", else: "Run E2E on this Mac"}
            </.button>
            <p class="meta muted" id="optional-host-check-help">{@verification_reason}</p>
          </div>
        </details>
        <details class="disclosure" id={"issue-instruction-panel-#{@selected.id}"} phx-mounted={JS.ignore_attributes("open")}>
          <summary>Saved instruction</summary>
          <form id={"issue-instruction-#{@selected.id}"} phx-submit="instruction" phx-target={@myself} class="field-stack disclosure-body">
            <input type="hidden" name="instruction[id]" value={@selected.id} />
            <label for="operator-instruction">Instruction for the next turn or resume</label>
            <textarea id="operator-instruction" name="instruction[text]" rows="3" maxlength="8000" required>{Map.get(@payload.operator.instructions, @selected.id, "")}</textarea>
            <.button type="submit">Save instruction</.button>
          </form>
        </details>
        <details :if={@selected.workspace} class="disclosure" id={"issue-changes-#{@selected.id}"} phx-mounted={JS.ignore_attributes("open")}>
          <summary>Saved changes</summary>
          <div class="disclosure-body">
            <p class="meta muted">{@selected.workspace}</p>
            <.button phx-click="changes" phx-target={@myself}>Inspect saved changes</.button>
            <pre :if={@inspection && @inspection.name == "Saved workspace changes"} class="code-panel">{@inspection.content}</pre>
          </div>
        </details>
        <details :if={@selected.workpad != ""} class="disclosure" id={"issue-workpad-#{@selected.id}"} phx-mounted={JS.ignore_attributes("open")}>
          <summary>Workpad</summary>
          <div class="disclosure-body">
            <p :if={@selected.workpad_updated_at} class="meta muted">
              Updated <time id={"workpad-time-#{@selected.id}"} phx-hook="LocalTime" datetime={@selected.workpad_updated_at}>{timestamp(@selected.workpad_updated_at)}</time>
            </p>
            <pre class="code-panel">{@selected.workpad}</pre>
          </div>
        </details>
        <details :if={@selected.artifacts != []} class="disclosure" id={"issue-artifacts-#{@selected.id}"} phx-mounted={JS.ignore_attributes("open")}>
          <summary>Registered artifacts ({length(@selected.artifacts)})</summary>
          <div class="disclosure-body">
            <ul class="artifact-list">
              <li :for={name <- @selected.artifacts}>
                <.button variant="quiet" phx-click="artifact" phx-value-name={name} phx-target={@myself}>{name}</.button>
              </li>
            </ul>
            <div :if={@inspection && @inspection.name in @selected.artifacts}>
              <h4>{@inspection.name}</h4>
              <pre class="code-panel">{@inspection.content}</pre>
            </div>
          </div>
        </details>
      </section>
    </article>
    """
  end

  defp board_lanes(issues) do
    groups = Enum.group_by(issues, & &1.state)
    order = ["Backlog", "Todo", "In Progress", "In Review", "Done"]
    other_states = Enum.sort(Map.keys(groups) -- order)
    Enum.map(order ++ other_states, &{&1, Map.get(groups, &1, [])})
  end

  defp session_history(assigns) do
    ~H"""
    <details class="disclosure session-history" id={"issue-history-#{@selected.id}"} open={@history_open} phx-mounted={JS.ignore_attributes("open")}>
      <summary>Session history <span class="meta muted">{length(@history_sessions)} saved runs</span></summary>
      <div class="disclosure-body">
        <p :if={@history_error} class="notice notice--error" role="alert">{@history_error}</p>
        <p :if={@history_sessions == [] && !@history_error} class="muted">No captured sessions yet. New runs will appear here.</p>
        <div :if={@history_sessions != []} class="history-controls">
          <form class="field-stack" phx-change="history_run" phx-target={@myself}>
            <label for={"history-run-#{@selected.id}"}>Run</label>
            <select id={"history-run-#{@selected.id}"} name="run_id">
              <option :for={run <- @history_sessions} value={run.id} selected={run.id == @history_run_id}>
                {timestamp(run.started_at)} · {run_status(run.status)}
              </option>
            </select>
          </form>
          <form class="field-stack" phx-change="history_kind" phx-target={@myself}>
            <label for={"history-kind-#{@selected.id}"}>Event type</label>
            <select id={"history-kind-#{@selected.id}"} name="kind">
              <option :for={{value, label} <- history_kinds()} value={value} selected={value == @history_kind}>{label}</option>
            </select>
          </form>
        </div>
        <p :if={@history_run} class="meta muted">A completed run means the session ended. The issue's Linear status shows whether the work is done.</p>
        <p :if={@history_run && @history_events == [] && !@history_error} class="muted">No events of this type.</p>
        <ol :if={@history_events != []} class="history-timeline" aria-label="Session events, newest first">
          <li :for={event <- @history_events} id={"history-event-#{@history_run_id}-#{event.id}"}>
            <div class="history-event-meta">
              <time id={"history-time-#{@history_run_id}-#{event.id}"} phx-hook="LocalTime" datetime={event.at} title={event.at}>{timestamp(event.at)}</time>
              <.badge tone={if event.kind == "error", do: "danger", else: "neutral"}>{history_kind_label(event.kind)}</.badge>
              <span :if={event.status} class="meta muted">{event.status}</span>
            </div>
            <p class="history-event-title">{event.title}</p>
            <details :if={event.text && event.text != ""} class="history-event-content" id={"history-content-#{@history_run_id}-#{event.id}"} phx-mounted={JS.ignore_attributes("open")}>
              <summary>Details</summary>
              <pre :if={event.kind in ["command", "tool", "error"]} class="code-panel">{event.text}</pre>
              <div :if={event.kind not in ["command", "tool", "error"]} class="history-message">{event.text}</div>
            </details>
          </li>
        </ol>
        <.button :if={@history_more} variant="quiet" phx-click="history_older" phx-target={@myself}>Load older events</.button>
        <p :if={@history_truncated} class="notice">Earlier events were removed by the history limit.</p>
        <p class="meta muted">History starts with runs captured after this update. Saves up to {@history_retention.max_runs} runs and {@history_retention.max_events} events per run. Private reasoning and raw tool output are not recorded.</p>
      </div>
    </details>
    """
  end

  defp history_kinds do
    [{"", "All events"}, {"message", "Messages"}, {"checkpoint", "Decisions & checkpoints"}, {"command", "Commands"}, {"tool", "Tools"}, {"error", "Errors"}, {"lifecycle", "Run events"}]
  end

  defp history_kind_label(kind),
    do: Enum.find_value(history_kinds(), kind, fn {value, label} -> if value == kind, do: label end)

  defp run_status("running"), do: "Running"
  defp run_status("completed"), do: "Completed run"
  defp run_status("failed"), do: "Failed"
  defp run_status("interrupted"), do: "Interrupted"
  defp run_status(status), do: status

  defp priority_label(1), do: "Urgent"
  defp priority_label(2), do: "High"
  defp priority_label(3), do: "Normal"
  defp priority_label(4), do: "Low"
  defp priority_label(_priority), do: "No"

  defp latest_activity(%{title: title}, _run), do: title

  defp latest_activity(nil, run) do
    if String.contains?(String.downcase(run.last_message || ""), "rate limit"),
      do: "Session is running. Open Session history for captured activity.",
      else: run.last_message || "Waiting for the next agent update."
  end

  defp queue_review_label("reviewing"), do: "Reviewing"
  defp queue_review_label("promoted"), do: "Ready issue selected"
  defp queue_review_label("no_match"), do: "No ready issue"
  defp queue_review_label("error"), do: "Review failed"
  defp queue_review_label("discarded"), do: "Review expired"
  defp queue_review_label("cooldown"), do: "Waiting"
  defp queue_review_label("disabled"), do: "Disabled"
  defp queue_review_label(_status), do: "Idle"
  defp queue_review_tone("reviewing"), do: "info"
  defp queue_review_tone("promoted"), do: "positive"
  defp queue_review_tone("error"), do: "attention"
  defp queue_review_tone(_status), do: "neutral"

  defp unavailable_reason(assigns) do
    cond do
      assigns.payload.operator.error -> "Repair the operator state first."
      assigns.board.error -> "Refresh the Linear board first."
      Map.get(assigns.board, :verifying, false) -> "A host verification is running."
      !assigns.payload.operator.paused -> "Pause intake first."
      assigns.payload.running != [] -> "Wait for active runs to finish."
      true -> nil
    end
  end

  defp review_reason(assigns, item, running) do
    cond do
      assigns.payload.operator.error -> "Repair the operator state first."
      assigns.board.error -> "Refresh the Linear board first."
      Map.get(assigns.board, :verifying, false) -> "A host verification is running."
      running != [] -> "Wait for this run to finish."
      item.comments_incomplete -> "Linear returned an incomplete workpad."
      item.state not in Config.settings!().tracker.active_states -> "This issue is outside the project's active states."
      true -> review_registration_reason(item, assigns.payload.operator.holds[item.id])
    end
  end

  defp review_registration_reason(%{workspace: nil} = item, hold) do
    unless OperatorBoard.review_workspace?(item, hold), do: "This issue has no verified local workspace."
  end

  defp review_registration_reason(_item, _hold), do: nil

  defp resolve_reason(%{comments_incomplete: true}, _reason), do: "Linear returned an incomplete workpad."
  defp resolve_reason(%{workspace: nil}, _reason), do: "This issue has no local workspace."
  defp resolve_reason(%{workpad: ""}, _reason), do: "This issue has no saved workpad."
  defp resolve_reason(_item, reason), do: reason

  defp passed?(item), do: match?(%{"status" => "passed"}, item.verification)

  defp checkpoint_summary(%{host_receipt_required: true}), do: "Chromium could not start inside the test agent's sandbox."
  defp checkpoint_summary(%{state_type: "completed"}), do: "Linear marks this issue done. Open Workpad for the recorded checks."
  defp checkpoint_summary(item), do: item.stage || "No saved progress yet."

  defp next_action_summary(text) do
    first = text |> String.split(~r/(?<=[.!?])\s+/, parts: 2) |> hd() |> String.trim()
    if String.length(first) <= 72, do: first, else: "Read the saved instruction in the details below."
  end

  defp terminal_issue?(item),
    do: Map.get(item, :state_type) in ["completed", "canceled"] or item.state in Config.settings!().tracker.terminal_states

  defp suggested_resolution(%{host_receipt_required: true, verification: %{"status" => "passed"}}),
    do: "The browser tests passed on this Mac for the current source. Continue the remaining checks."

  defp suggested_resolution(_item), do: ""

  defp verification_status(nil, _board, _host_reason), do: nil
  defp verification_status(%{host_receipt_required: true}, _board, reason) when is_binary(reason), do: {"Unavailable", "neutral"}

  defp verification_status(item, board, _host_reason) do
    if Map.get(board, :verifying_issue) == item.id do
      {"Running", "info"}
    else
      receipt_badge(item.verification)
    end
  end

  defp receipt_badge(%{"status" => "passed"}), do: {"Passed", "positive"}
  defp receipt_badge(%{"status" => "failed"}), do: {"Failed", "danger"}
  defp receipt_badge(%{"status" => "stale"}), do: {"Stale", "attention"}
  defp receipt_badge(_receipt), do: nil

  defp queue_empty(%{updated_at: nil, error: nil}, _filter, _search), do: "Loading issues…"
  defp queue_empty(%{error: error}, _filter, _search) when is_binary(error), do: "No saved issues are available."
  defp queue_empty(_board, "attention", _search), do: "No issues need attention. Open Board to see where work stands."
  defp queue_empty(_board, "all", search) when search != "", do: "No issues match your search."
  defp queue_empty(_board, _filter, _search), do: "No issues in the project."

  defp issue_status(item, payload) do
    cond do
      get_in(payload.operator.holds, [item.id, "reason"]) == "awaiting_review" -> "Awaiting review"
      Map.has_key?(payload.operator.holds, item.id) -> "Held"
      item.attention -> "Needs attention"
      Enum.any?(payload.running, &(&1.issue_id == item.id)) -> "Running"
      dependency_status(item) == :unknown -> "Check dependencies"
      dependency_status(item) == :waiting -> "Waiting on dependency"
      true -> item.state
    end
  end

  defp issue_tone(item, payload) do
    case issue_status(item, payload) do
      status when status in ["Awaiting review", "Held", "Needs attention", "Waiting on dependency", "Check dependencies"] -> "attention"
      "Running" -> "info"
      _ -> "neutral"
    end
  end

  defp dependency_status(item) do
    dependencies = Map.get(item, :dependencies, [])
    terminal = Config.settings!().tracker.terminal_states

    cond do
      Map.get(item, :dependencies_incomplete, false) or Enum.any?(dependencies, &is_nil(&1.state)) -> :unknown
      Enum.any?(dependencies, &(Map.get(&1, :state_type) not in ["completed", "canceled"] and &1.state not in terminal)) -> :waiting
      true -> :ready
    end
  end

  defp telegram_label(%{error: error}) when is_binary(error), do: "Connection issue"
  defp telegram_label(%{status: "connected"}), do: "Connected"
  defp telegram_label(%{status: "waiting for private pairing"}), do: "Pairing"
  defp telegram_label(_telegram), do: "Setup needed"

  defp telegram_test_label("pending"), do: "Waiting for your reply"
  defp telegram_test_label("accepted"), do: "Accepted"
  defp telegram_test_label("declined"), do: "Declined"
  defp telegram_test_label(_status), do: "No result yet"

  defp timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _} -> Calendar.strftime(datetime, "%b %d, %H:%M UTC")
      _ -> value
    end
  end

  defp timestamp(_value), do: nil
end
