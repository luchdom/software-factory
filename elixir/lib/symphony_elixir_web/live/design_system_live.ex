defmodule SymphonyElixirWeb.DesignSystemLive do
  @moduledoc "Local examples of shared dashboard components with synthetic issues."

  use Phoenix.LiveView, layout: {SymphonyElixirWeb.Layouts, :app}

  import SymphonyElixirWeb.DashboardComponents, only: [badge: 1, button: 1, issue_views: 1]

  @issues [
    %{id: "INV-101", title: "Confirm the pick ticket format", state: "Backlog"},
    %{id: "INV-102", title: "Review how a long item name appears on the warehouse display", state: "Todo"}
  ]

  @examples [{"empty", "Empty attention queue"}, {"populated", "Issues need attention"}, {"loading", "Loading"}, {"stale", "Refresh failed"}]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       view: "attention",
       example: "empty",
       examples: @examples,
       issues: @issues,
       selected: hd(@issues),
       drawer: nil
     )}
  end

  @impl true
  def handle_event("filter", %{"filter" => view}, socket) when view in ~w(attention all board) do
    {:noreply, assign(socket, view: view, drawer: nil)}
  end

  def handle_event("choose_example", %{"example" => example}, socket) when example in ~w(empty populated loading stale) do
    {:noreply, assign(socket, example: example, drawer: nil)}
  end

  def handle_event("choose_issue", %{"id" => id}, socket) do
    issue = Enum.find(@issues, &(&1.id == id))

    case socket.assigns.view do
      "attention" -> {:noreply, assign(socket, :selected, issue || socket.assigns.selected)}
      _ -> {:noreply, assign(socket, :drawer, issue)}
    end
  end

  def handle_event("close_issue", _params, socket), do: {:noreply, assign(socket, :drawer, nil)}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :attention_count, if(assigns.example in ~w(populated stale), do: length(@issues), else: 0))

    ~H"""
    <section class="dashboard-shell">
      <h1>Dashboard design system</h1>
      <section class="operator-panel" aria-labelledby="issue-views-heading">
        <div class="issues-heading">
          <h2 id="issue-views-heading">Issue views</h2>
          <form class="field-stack" phx-change="choose_example">
            <label for="catalogue-example">Example state</label>
            <select id="catalogue-example" name="example">
              <option :for={{value, label} <- @examples} value={value} selected={@example == value}>{label}</option>
            </select>
          </form>
        </div>

        <p :if={@example == "stale"} class="notice notice--error" role="alert">Project refresh failed. Showing the last saved issues.</p>

        <.issue_views view={@view} attention_count={@attention_count} issue_count={if(@example == "loading", do: 0, else: length(@issues))}>
          <:rail :if={@view == "attention" && @attention_count > 0}>
            <nav class="issue-list" aria-label="Issues that need attention">
              <button :for={issue <- @issues} type="button" class="issue-row" phx-click="choose_issue" phx-value-id={issue.id} aria-pressed={to_string(issue.id == @selected.id)}>
                <span class="mono meta">{issue.id}</span>
                <span>{issue.title}</span>
              </button>
            </nav>
            <form class="issue-picker field-stack" phx-change="choose_issue">
              <label for="catalogue-issue">Selected issue</label>
              <select id="catalogue-issue" name="id">
                <option :for={issue <- @issues} value={issue.id} selected={issue.id == @selected.id}>{issue.id} · {issue.title}</option>
              </select>
            </form>
          </:rail>

          <p :if={@example == "loading"} class="queue-empty muted" role="status">Loading issues…</p>
          <p :if={@view == "attention" && @example == "empty"} class="queue-empty muted" role="status">
            No issues need attention. Open Board to see where work stands.
          </p>
          <article :if={@view == "attention" && @attention_count > 0} class="issue-detail">
            <div class="issue-detail-meta"><span class="mono">{@selected.id}</span><.badge tone="attention">Needs attention</.badge></div>
            <h3>{@selected.title}</h3>
            <p>Review the saved checkpoint before returning this issue to Todo.</p>
          </article>

          <div :if={@view == "all" && @example != "loading"} class="issue-table-wrap" role="region" aria-label="All project issues" tabindex="0">
            <table class="issue-table">
              <thead><tr><th scope="col">Issue</th><th scope="col">Linear status</th></tr></thead>
              <tbody>
                <tr :for={issue <- @issues}>
                  <td><button type="button" class="table-issue" phx-click="choose_issue" phx-value-id={issue.id} aria-haspopup="dialog"><span class="mono meta">{issue.id}</span>{issue.title}</button></td>
                  <td><.badge>{issue.state}</.badge></td>
                </tr>
              </tbody>
            </table>
          </div>

          <div :if={@view == "board" && @example != "loading"} class="board-columns" role="region" aria-label="Board by Linear status" tabindex="0">
            <section :for={issue <- @issues} class="board-lane" aria-label={issue.state}>
              <h3>{issue.state} <.badge>1</.badge></h3>
              <div class="lane-cards">
                <button type="button" class="issue-row" phx-click="choose_issue" phx-value-id={issue.id} aria-haspopup="dialog"><span class="mono meta">{issue.id}</span>{issue.title}</button>
              </div>
            </section>
          </div>
        </.issue_views>
      </section>

      <dialog :if={@drawer} id="catalogue-drawer" class="issue-drawer" phx-hook="IssueDrawer" aria-labelledby="catalogue-drawer-title">
        <div class="drawer-top">
          <span>Issue details</span>
          <.button variant="quiet" phx-click="close_issue" data-drawer-close="true">Close details</.button>
        </div>
        <article class="issue-detail">
          <div class="issue-detail-meta"><span class="mono">{@drawer.id}</span><.badge>{@drawer.state}</.badge></div>
          <h3 id="catalogue-drawer-title">{@drawer.title}</h3>
        </article>
      </dialog>
    </section>
    """
  end
end
