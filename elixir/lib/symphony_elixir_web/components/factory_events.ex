defmodule SymphonyElixirWeb.FactoryEvents do
  @moduledoc false

  use Phoenix.Component
  import SymphonyElixirWeb.FactoryComponents
  alias SymphonyElixirWeb.FactoryWorkflow

  @kinds [{"", "All types"}, {"lifecycle", "Lifecycle"}, {"message", "Message"}, {"command", "Command"}, {"tool", "Tool"}, {"checkpoint", "Checkpoint"}, {"error", "Error"}]

  attr(:page, :map, default: nil)
  attr(:filters, :map, required: true)
  attr(:recent, :list, required: true)
  attr(:previous, :boolean, required: true)
  attr(:scope, :list, required: true)
  attr(:base, :string, required: true)

  @spec events(map()) :: Phoenix.LiveView.Rendered.t()
  def events(assigns) do
    assigns = assign(assigns, :types, @kinds)

    ~H"""
    <section class="panel ledger" id="factory-event-log" phx-hook="FactoryEventLayout" data-layout={@filters.layout} aria-label="Event log">
      <header class="ledger-head">
        <div class="ledger-title"><span class="section-symbol"><.icon name="log" /></span><div><h2>Retained events</h2><p class="meta">Public activity · {if @filters.issue, do: @filters.issue, else: "Project scope"}</p></div></div>
        <div class="view-switch" role="group" aria-label="Event layout">
          <button type="button" phx-click="event_layout" phx-value-layout="table" aria-pressed={to_string(@filters.layout == "table")}><.icon name="table" size={15} />Table</button>
          <button type="button" phx-click="event_layout" phx-value-layout="list" aria-pressed={to_string(@filters.layout == "list")}><.icon name="log" size={15} />List</button>
        </div>
      </header>
      <form id="factory-event-filters" class="ledger-tools" phx-change="event_filters">
        <label class="search"><.icon name="search" size={16} /><span class="sr-only">Search events</span>
          <input name="search" type="search" value={@filters.search} placeholder="Search events" maxlength="120" phx-debounce="250" />
        </label>
        <label class="filter-select"><span class="sr-only">Issue scope</span>
          <select name="issue">
            <option value="" selected={is_nil(@filters.issue)}>All issues</option>
            <option :for={ident <- @scope} value={ident} selected={ident == @filters.issue}>{ident}</option>
          </select>
        </label>
        <label class="filter-select"><span class="sr-only">Event type</span>
          <select name="kind">
            <option :for={{value, label} <- @types} value={value} selected={value == @filters.kind}>{label}</option>
          </select>
        </label>
        <label class="filter-select"><span class="sr-only">Sort events</span>
          <select name="sort">
            <option value="newest" selected={@filters.sort == "newest"}>Newest first</option>
            <option value="oldest" selected={@filters.sort == "oldest"}>Oldest first</option>
          </select>
        </label>
        <.link :if={@filters.run} patch={path(@base, "events", %{issue: @filters.issue})} class="button">All runs</.link>
      </form>
      <p :if={!@page} class="panel-empty" role="status">Loading retained events…</p>
      <p :if={@page && @page.error} class="panel-empty" role="status">{@page.error}</p>
      <p :if={@page && @page.retention_gap} class="panel-empty" role="status">Older activity may be missing because of retention.</p>
      <p :if={@page && @page.events == [] && !@page.error} class="panel-empty" role="status">No retained events match these filters.</p>
      <div :if={@filters.layout != "list" && @recent != []} class={["ledger-scroll", "table-wrap", @filters.layout == "auto" && "factory-auto-table"]} role="region" aria-label="Retained event table" tabindex="0">
        <table class="record-table">
          <thead><tr><th scope="col" aria-sort={if @filters.sort == "newest", do: "descending", else: "ascending"}>Time</th><th scope="col">Event</th><th scope="col">Run</th><th scope="col">Issue</th><th scope="col">Type</th><th scope="col">Action</th></tr></thead>
          <tbody>
            <tr :for={event <- @recent} id={"table-#{event_dom_id(event)}"}>
              <td><time class="mono" datetime={event.at} title={event.at}>{utc_time(event.at)}</time></td>
              <td class="board-table-title">{event.title}</td>
              <td class="mono">{String.slice(event.run_id, -8, 8)}</td>
              <td class="mono">{event.issue_identifier}</td>
              <td>{String.capitalize(event.kind)}</td>
              <td><.event_open event={event} /></td>
            </tr>
          </tbody>
        </table>
      </div>
      <div :if={@filters.layout != "table" && @recent != []} class={["event-log", @filters.layout == "auto" && "factory-auto-list"]}>
        <div :for={event <- @recent} id={"list-#{event_dom_id(event)}"} class="event-list-entry">
          <FactoryWorkflow.recent_row event={event} />
          <div class="event-list-actions"><span class="meta mono">{event.issue_identifier}</span><.event_open event={event} /></div>
        </div>
      </div>
      <footer :if={@page} class="ledger-foot">
        <p class="meta">{length(@recent)} {if length(@recent) == 1, do: "event", else: "events"} on this page</p>
        <div class="pager">
          <button type="button" class="button" phx-click="events_previous" disabled={!@previous}>Previous page</button>
          <button type="button" class="button" phx-click="events_next" disabled={!@page.cursor}>Next page</button>
        </div>
      </footer>
    </section>
    """
  end

  attr(:event, :map, required: true)

  defp event_open(assigns) do
    ~H"""
    <button type="button" class="text-action row-open" phx-click="open_event" phx-value-key={event_key(@event)}
      aria-label={"View event #{@event.title}"} aria-haspopup="dialog">
      <.icon name="right" size={15} />
    </button>
    """
  end

  attr(:event, :map, required: true)
  attr(:base, :string, required: true)

  @spec details(map()) :: Phoenix.LiveView.Rendered.t()
  def details(assigns) do
    ~H"""
    <.dialog id="factory-event-details" title="Event details" close="close_event">
      <div class="event-details factory-detail-stack">
        <h3>{@event.title}</h3>
        <dl class="issue-facts">
          <dt>Time</dt><dd><time datetime={@event.at}>{utc_time(@event.at)}</time><br /><code class="meta mono">{@event.at}</code></dd>
          <dt>Issue</dt><dd class="mono">{@event.issue_identifier}</dd>
          <dt>Run</dt><dd class="mono">{@event.run_id}</dd>
          <dt>Type</dt><dd>{String.capitalize(@event.kind)}</dd>
          <dt :if={@event.status}>Status</dt><dd :if={@event.status}>{@event.status}</dd>
        </dl>
        <p :if={@event.text && @event.text != ""}>{@event.text}</p>
        <.link patch={path(@base, "overview", %{session: @event.run_id, session_issue: @event.issue_identifier})}>Open session workflow</.link>
      </div>
    </.dialog>
    """
  end

  @spec event_key(map()) :: String.t()
  def event_key(event), do: "#{event.issue_identifier}~#{event.issue_id}~#{event.run_id}~#{event.id}"

  defp event_dom_id(event), do: "project-event-#{event.run_id}-#{event.id}"
end
