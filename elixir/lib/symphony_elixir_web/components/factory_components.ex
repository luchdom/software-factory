defmodule SymphonyElixirWeb.FactoryComponents do
  @moduledoc """
  Shared components for the Software Factory dashboard and its local catalogue.
  """

  use Phoenix.Component

  alias Phoenix.LiveView.JS

  @paths %{
    "overview" => "/",
    "board" => "/board",
    "agents" => "/agents",
    "analytics" => "/analytics",
    "events" => "/events",
    "settings" => "/settings"
  }

  @navigation [
    {:workflow, "overview", "Workflow"},
    {:board, "board", "Board"},
    {:agents, "agents", "Agents"},
    {:analytics, "analytics", "Analytics"},
    {:events, "events", "Event log"}
  ]

  @icons %{
    "overview" => "M3 3h7v8H3z M14 3h7v5h-7z M14 12h7v9h-7z M3 15h7v6H3z",
    "agents" => "M8 5v-2m8 2v-2 M6 6h12l2 2v9l-2 2H6l-2-2V8z M8 11v2m8-2v2m-6 3h4 M2 10v4m20-4v4",
    "person" => "M16 7a4 4 0 1 1-8 0 4 4 0 0 1 8 0 M4 21v-2a8 8 0 0 1 16 0v2",
    "activity" => "M2 12h5l3-7 4 14 3-7h5",
    "branch" => "M5 5v12a3 3 0 1 0 3 3 M5 13c0-4 10-1 11-7 M13 5a3 3 0 1 0 6 0a3 3 0 1 0-6 0 M2 4a3 3 0 1 0 6 0a3 3 0 1 0-6 0",
    "layers" => "M3 8l9-5 9 5-9 5z M3 12l9 5 9-5m-18 4 9 5 9-5",
    "clock" => "M21 12a9 9 0 1 1-18 0a9 9 0 0 1 18 0 M12 7v6l4 2",
    "check" => "M5 12l4 4L19 6",
    "check-circle" => "M21 12a9 9 0 1 1-18 0a9 9 0 0 1 18 0 M8 12l3 3 5-6",
    "token" => "M4 7l8-4 8 4-8 4z M4 7v10l8 4 8-4V7 M12 11v10",
    "pause" => "M8 5v14m8-14v14",
    "play" => "M7 4l12 8-12 8z",
    "down" => "M6 9l6 6 6-6",
    "right" => "M9 6l6 6-6 6",
    "arrow" => "M4 12h16m-6-6 6 6-6 6",
    "close" => "M5 5l14 14m0-14L5 19",
    "search" => "M16 10a6 6 0 1 1-12 0 6 6 0 0 1 12 0 M15 15l6 6",
    "inspect" => "M8 3H3v5m13-5h5v5M3 16v5h5m13-5h5v-5 M15 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0",
    "signal" => "M4 19v-3m5 3v-7m5 7V8m5 11V4",
    "log" => "M8 5h13M8 12h13M8 19h13 M3 5h.2M3 12h.2M3 19h.2",
    "calendar" => "M4 5h16v15H4z M4 10h16 M8 3v4m8-4v4",
    "handoff" => "M3 7h15l-4-4m4 4-4 4 M21 17H6l4 4m-4-4 4-4",
    "lock" => "M5 10h14v11H5z M8 10V7a4 4 0 0 1 8 0v3",
    "server" => "M3 4h18v7H3z M3 14h18v7H3z M6 7h1m-1 10h1",
    "flag" => "M5 21V3m0 1c5-4 8 4 14 0v9c-6 4-9-4-14 0",
    "book" => "M3 5c4-1 6 0 9 2 3-2 5-3 9-2v14c-4-1-6 0-9 2-3-2-5-3-9-2z M12 7v14",
    "table" => "M3 4h18v16H3z M3 9h18 M9 9v11",
    "info" => "M21 12a9 9 0 1 1-18 0a9 9 0 0 1 18 0 M12 11v6m0-10v.3",
    "settings" =>
      "M9.2 2h5.6l.4 2.3 1.6.9 2.2-.8 2.8 4.9-1.8 1.5v1.9l1.8 1.5-2.8 4.9-2.2-.8-1.6.9-.4 2.3H9.2l-.4-2.3-1.6-.9-2.2.8-2.8-4.9L4 12.7v-1.9L2.2 9.3 5 4.4l2.2.8 1.6-.9z M15.5 12a3.5 3.5 0 1 1-7 0a3.5 3.5 0 1 1 7 0"
  }

  @portraits %{
    "planner" => "#2468f5",
    "product-manager" => "#fc672c",
    "product-designer" => "#e64772",
    "tasker" => "#f2b311",
    "auditor" => "#7953e9",
    "dotnet" => "#039974",
    "react" => "#2468f5",
    "nextjs-mui" => "#4277ae",
    "qa" => "#039974",
    "staff-engineer" => "#7953e9",
    "code-reviewer" => "#4277ae",
    "coordinator" => "#fc672c"
  }

  @spec utc_time(String.t() | nil) :: String.t() | nil
  def utc_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _} -> Calendar.strftime(time, "%b %d, %H:%M UTC")
      _ -> value
    end
  end

  def utc_time(_), do: nil

  @spec path(String.t(), String.t(), map()) :: String.t()
  def path(base, view, params \\ %{}) do
    suffix = Map.fetch!(@paths, view)
    route = if base != "" and suffix == "/", do: base, else: base <> suffix
    query = URI.encode_query(Map.reject(params, fn {_key, value} -> value in [nil, ""] end))
    if query == "", do: route, else: route <> "?" <> query
  end

  attr(:name, :string, required: true)
  attr(:size, :integer, default: 18)

  @spec icon(map()) :: Phoenix.LiveView.Rendered.t()
  def icon(assigns) do
    assigns = assign(assigns, :path, Map.fetch!(@icons, assigns.name))

    ~H"""
    <svg class="factory-icon glyph" width={@size} height={@size} viewBox="0 0 24 24" aria-hidden="true" focusable="false" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round">
      <path d={@path} />
    </svg>
    """
  end

  attr(:role, :string, default: nil)
  attr(:size, :integer, default: 40)

  @spec avatar(map()) :: Phoenix.LiveView.Rendered.t()
  def avatar(assigns) do
    color = Map.get(@portraits, assigns.role, Map.fetch!(@portraits, "coordinator"))

    assigns =
      assign(assigns,
        style: "--avatar-size: #{assigns.size}px; --portrait-color: #{color}"
      )

    ~H"""
    <span class="avatar" style={@style} aria-hidden="true"><span class="portrait"></span></span>
    """
  end

  attr(:state, :string, required: true)
  attr(:label, :string, required: true)

  @spec status(map()) :: Phoenix.LiveView.Rendered.t()
  def status(assigns) do
    ~H"""
    <span class={["status", "status-#{@state}"]}>{@label}</span>
    """
  end

  attr(:notice, :string, default: nil)
  attr(:confirming, :boolean, default: false)
  attr(:control, :map, required: true)
  attr(:scope_token, :string, default: "")
  attr(:writable, :boolean, default: false)
  attr(:busy, :boolean, default: false)

  @spec external_session(map()) :: Phoenix.LiveView.Rendered.t()
  def external_session(assigns) do
    run = assigns.control.run
    {tone, label} = external_run_status(run)
    writable = assigns.writable and assigns.control[:selected] != false
    assigns = assign(assigns, run: run, writable: writable, tone: tone, label: label)

    ~H"""
    <section class="issue-run" aria-label="External project workflow">
      <div class="issue-section-head">
        <.icon name="activity" size={18} /><h2>External project workflow</h2>
        <.status :if={@run} state={@tone} label={@label} />
      </div>
      <p :if={!@control.available} class="issue-empty" role="status">The project controller is unavailable. Check the external controller for this project.</p>
      <p :if={@control.available && @control[:selected] == false} class="issue-empty">Another project is selected in External controller. Select this project there to resume intake or control its run.</p>
      <p :if={@control.available && !@run} class="issue-empty">No current run.</p>
      <dl :if={@run} class="issue-facts">
        <dt>Issue</dt><dd><strong>{@run.issue}</strong></dd>
        <dt>Phase</dt><dd>{display_field(@run.phase)}</dd>
        <dt>Stage</dt><dd>{display_field(@run.stage)}</dd>
        <dt>Active role</dt><dd>{display_field(@run.role)}</dd>
        <dt>Run</dt><dd><code>{@run.id}</code></dd>
      </dl>
      <p :if={@run && @run.summary != ""} class="issue-note">{@run.summary}</p>
      <div :if={@control.available && @control.next_action != ""} class="issue-next">
        <strong>Next action</strong><p class="issue-note">{@control.next_action}</p>
      </div>
      <button :if={@writable && @run && @run[:active] != false && !@run.held} type="button" class="button issue-stop"
        id="external-stop-trigger" phx-click="ask_external_stop" phx-value-scope={@scope_token}
        phx-value-revision={@control.revision} phx-value-run={@run.id} disabled={@busy}
        aria-expanded={to_string(@confirming)} aria-controls="external-stop-confirmation">Stop current run</button>
      <div :if={@confirming && @run} id="external-stop-confirmation" class="issue-confirm" role="group" aria-labelledby="external-stop-question"
        phx-mounted={JS.focus(to: "#external-stop-cancel")}>
        <strong id="external-stop-question">Stop the current run for {@run.issue}?</strong>
        <p>The external controller will pause intake and hold run <code>{@run.id}</code>. Its saved work remains available.</p>
        <div class="issue-confirm-actions">
          <button type="button" class="button issue-stop-confirm" phx-click="external_run" phx-value-action="stop"
            phx-value-scope={@scope_token} phx-value-revision={@control.revision} phx-value-run={@run.id}
            disabled={@busy} phx-disable-with="Stopping…">Confirm stop</button>
          <button type="button" class="button" id="external-stop-cancel" phx-click={JS.push("cancel_external_stop") |> JS.focus(to: "#external-stop-trigger")}>Cancel</button>
        </div>
      </div>
      <button :if={@writable && @run && @run.held} type="button" class="button" phx-click="external_run" phx-value-action="resume-run"
        phx-value-scope={@scope_token} phx-value-revision={@control.revision} phx-value-run={@run.id}
        disabled={@busy || @run.phase == "stopping"} phx-disable-with="Resuming…">Resume held run</button>
      <p :if={@notice} id="external-run-notice" class="notice" tabindex="-1" role="status">{@notice}</p>
    </section>
    """
  end

  defp external_run_status(%{active: false, phase: phase}), do: {"complete", String.capitalize(phase)}
  defp external_run_status(%{phase: "stopping"}), do: {"waiting", "Stopping"}
  defp external_run_status(%{held: true}), do: {"waiting", "Held"}
  defp external_run_status(%{phase: "needs_decision"}), do: {"waiting", "Waiting for a decision"}
  defp external_run_status(%{phase: "blocked"}), do: {"waiting", "Blocked"}
  defp external_run_status(_), do: {"working", "Active"}

  defp display_field(""), do: "Unreported"
  defp display_field(value), do: if(String.contains?(value, " "), do: value, else: String.replace(value, ["_", "-"], " "))

  attr(:label, :string, required: true)
  attr(:value, :any, required: true)
  attr(:note, :string, default: nil)
  attr(:icon, :string, required: true)

  @spec metric(map()) :: Phoenix.LiveView.Rendered.t()
  def metric(assigns) do
    ~H"""
    <article class="metric">
      <div class="metric-label"><.icon name={@icon} size={15} /><span>{@label}</span></div>
      <div class="metric-value"><strong>{@value || "—"}</strong></div>
      <span :if={@note} class="metric-note">{@note}</span>
    </article>
    """
  end

  attr(:id, :string, required: true)
  attr(:base, :string, default: "/factory")
  attr(:view, :atom, required: true)
  attr(:title, :string, required: true)
  attr(:context, :string, required: true)
  attr(:counts, :map, default: nil)
  attr(:intake, :string, default: nil)
  attr(:intake_status, :string, default: nil)
  attr(:writable, :boolean, default: false)
  attr(:catalogue, :boolean, default: false)
  attr(:setup, :boolean, default: false)
  attr(:definition, :boolean, default: false)
  attr(:selection, :map, default: %{})
  attr(:intake_disabled, :boolean, default: false)
  attr(:intake_pending, :atom, default: nil, values: [nil, :pause, :resume_intake])
  attr(:scope_token, :string, default: "")
  attr(:control_revision, :integer, default: nil)
  slot(:scope)
  slot(:inner_block, required: true)

  @spec shell(map()) :: Phoenix.LiveView.Rendered.t()
  def shell(assigns) do
    assigns = assign(assigns, navigation: @navigation, intake_paused: assigns.intake == "Intake paused")

    ~H"""
    <a class="skip-link" href="#main">Skip to dashboard</a>
    <div class="app-shell factory-shell" id={@id}>
      <header class="masthead">
        <a class="brand" href={path(@base, "overview")} aria-label="Symphony workflow">
          <span class="brand-mark" aria-hidden="true"><i></i><i></i><i></i></span><strong>Symphony</strong>
        </a>
        <nav :if={!@setup} class="main-nav" aria-label="Dashboard views">
          <.link :for={{view, key, name} <- @navigation} patch={if @view != :catalogue, do: path(@base, key, if(view in [:workflow, :agents], do: @selection, else: %{}))} href={if @view == :catalogue, do: path(@base, key)} aria-current={if @view == view, do: "page"}>
            <.icon :if={view == :workflow} name="overview" size={15} />{name}
          </.link>
        </nav>
        <div class="mast-tools">
          <div class="runtime-strip" aria-label="Runtime status">
            <span :if={@counts}><i class="dot-running"></i><b>{@counts.running}</b> running</span>
            <span :if={@counts}><i class="dot-waiting"></i><b>{@counts.blocked}</b> blocked</span>
            <span :if={@intake_status || @intake}>{@intake_status || @intake}</span>
            <span :if={!@counts} class="meta">{if @setup, do: "Workflow setup", else: "Runtime snapshot unavailable"}</span>
            <span class="factory-connection" id={"#{@id}-transport"} phx-hook="FactoryConnection" phx-mounted={JS.ignore_attributes("hidden")} hidden role="status">
              Disconnected · Showing the last update
            </span>
          </div>
          <button :if={@writable && @intake} class="intake-button" type="button" phx-click="intake"
            data-state={if @intake_paused, do: "paused", else: "open"}
            phx-value-scope={@scope_token} phx-value-revision={@control_revision} phx-value-action={if @intake_paused, do: "resume", else: "pause"}
            disabled={@intake_disabled || @intake_pending != nil}
            aria-busy={to_string(@intake_pending != nil)} phx-disable-with={intake_action(@intake_paused, if(@intake_paused, do: :resume_intake, else: :pause))}>
            <.icon name={if @intake_paused, do: "play", else: "pause"} size={13} />
            {intake_action(@intake_paused, @intake_pending)}
          </button>
          <span :if={!@writable} class="meta factory-intake-readonly">Read-only</span>
          <.link patch={if @view != :catalogue, do: path(@base, "settings")} href={if @view == :catalogue, do: path(@base, "settings")}
            class="gear-link" aria-label="Settings" title="Settings" aria-current={if @view == :settings, do: "page"}>
            <.icon name="settings" size={19} />
          </.link>
        </div>
      </header>
      <main id="main" tabindex="-1">
        <div class="page-head">
          <div><h1 id="page-title" tabindex="-1">{@title}</h1><p id="page-context">{@context}</p></div>
          {render_slot(@scope)}
        </div>
        {render_slot(@inner_block)}
      </main>
      <footer class="workspace-footer">
        <span>Symphony Software Factory</span>
        <button :if={@definition} type="button" phx-click="definition" aria-haspopup="dialog"><.icon name="branch" size={14} />Workflow definition</button>
        <a :if={@catalogue} href={"#{@base}/design-system"}><.icon name="layers" size={14} />Design system</a>
        <a :if={@view != :catalogue && !@setup} href="/legacy">Legacy dashboard</a>
      </footer>
    </div>
    """
  end

  defp intake_action(_paused, :pause), do: "Pausing…"
  defp intake_action(_paused, :resume_intake), do: "Resuming…"
  defp intake_action(true, nil), do: "Resume intake"
  defp intake_action(false, nil), do: "Pause intake"

  attr(:id, :string, required: true)
  attr(:title, :string, required: true)
  attr(:type, :string, default: "default")
  attr(:close, :string, required: true)
  slot(:inner_block, required: true)

  @spec dialog(map()) :: Phoenix.LiveView.Rendered.t()
  def dialog(assigns) do
    ~H"""
    <dialog id={@id} class={["factory-modal", "factory-modal-#{@type}"]} aria-labelledby={"#{@id}-title"}
      phx-hook="FactoryDialog" phx-mounted={JS.ignore_attributes("open")}>
      <header class="dialog-head">
        <h2 id={"#{@id}-title"}>{@title}</h2>
        <button type="button" class="icon-button" phx-click={@close} data-dialog-close aria-label={"Close #{@title}"}>
          <.icon name="close" size={16} />
        </button>
      </header>
      <div id={"#{@id}-body"} class="dialog-body">{render_slot(@inner_block)}</div>
    </dialog>
    """
  end

  attr(:id, :string, required: true)
  attr(:label, :string, required: true)
  attr(:meta, :string, default: nil)
  attr(:icon, :string, required: true)
  attr(:open, :boolean, default: false)
  slot(:inner_block, required: true)

  @spec evidence(map()) :: Phoenix.LiveView.Rendered.t()
  def evidence(assigns) do
    ~H"""
    <details id={@id} class="issue-disclosure" open={@open} phx-mounted={JS.ignore_attributes("open")}>
      <summary>
        <.icon name={@icon} size={16} />
        <span class="issue-disclosure-name">{@label}</span>
        <span :if={@meta} class="issue-disclosure-meta">{@meta}</span>
        <span class="issue-chevron"><.icon name="down" size={14} /></span>
      </summary>
      <div class="issue-disclosure-body">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  attr(:stages, :list, required: true)
  attr(:selected, :string, default: nil)
  attr(:empty, :string, required: true)
  attr(:inspector_id, :string, default: "factory-inspector")

  @spec stage_grid(map()) :: Phoenix.LiveView.Rendered.t()
  def stage_grid(assigns) do
    assigns = assign(assigns, :nodes, Enum.with_index(assigns.stages))

    ~H"""
    <div class="graph-surface">
      <ol :if={@nodes != []} class="graph-grid" aria-label="Workflow stages in handoff order">
        <li :for={{stage, index} <- @nodes} id={"stage-#{stage.id}"} class="graph-node" style={node_position(index)}>
          <span :if={index + 1 < length(@nodes)} aria-hidden="true"
            class={["wire", wire_direction(index), if(stage.state == "complete", do: "traversed"), if(stage.state == "working", do: "current")]}></span>
          <button class={["station", "is-#{stage.state}"]} type="button" phx-click="inspect_stage" phx-value-id={stage.id}
            aria-pressed={to_string(stage.id == @selected)} aria-controls={@inspector_id}>
            <span class="step-number" aria-hidden="true">{String.pad_leading(Integer.to_string(index + 1), 2, "0")}</span>
            <span class="station-copy"><strong class="station-name">{stage.label}</strong><.status state={stage.state} label={stage.result} /></span>
          </button>
        </li>
      </ol>
      <div :if={@nodes == []} class="graph-empty panel-empty"><.icon name="branch" size={24} /><p>{@empty}</p></div>
    </div>
    """
  end

  defp wire_direction(index) when rem(index, 3) == 2, do: "south"
  defp wire_direction(index) when rem(div(index, 3), 2) == 0, do: "east"
  defp wire_direction(_index), do: "west"

  defp node_position(index) do
    row = div(index, 3)
    offset = rem(index, 3)
    column = if rem(row, 2) == 0, do: offset + 1, else: 3 - offset
    "--row: #{row + 1}; --col: #{column}"
  end

  attr(:agent, :map, required: true)
  attr(:selected, :string, default: nil)

  @spec agent_row(map()) :: Phoenix.LiveView.Rendered.t()
  def agent_row(assigns) do
    ~H"""
    <button class="roster-agent" type="button" phx-click="inspect_agent" phx-value-id={@agent.id} aria-pressed={to_string(@selected == @agent.id)}>
      <.avatar role={@agent.role} size={32} />
      <strong>{@agent.label}<small :if={@agent.instance} class="meta mono"> {@agent.instance}</small></strong>
      <.status state={@agent.state} label={@agent.status_label} />
    </button>
    """
  end

  attr(:request, :map, required: true)

  @spec request_strip(map()) :: Phoenix.LiveView.Rendered.t()
  def request_strip(assigns) do
    ~H"""
    <div id={"request-strip-#{@request.dom_id}"} class="request-strip" data-kind={@request.tone}>
      <span class="request-mark"><.icon name={@request.icon} size={19} /></span>
      <div class="request-copy"><strong>{@request.label}</strong><p>{@request.question}</p></div>
      <button type="button" class="request-action" phx-click="open_request" phx-value-id={@request.dom_id} aria-haspopup="dialog">
        <.icon name="right" size={15} />{@request.action}
      </button>
    </div>
    """
  end
end
