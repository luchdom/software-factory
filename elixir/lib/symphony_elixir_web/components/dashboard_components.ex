defmodule SymphonyElixirWeb.DashboardComponents do
  @moduledoc "Shared controls and status labels for the Symphony dashboard."

  use Phoenix.Component

  attr(:variant, :string, default: "secondary", values: ~w(primary secondary quiet danger filter))
  attr(:type, :string, default: "button", values: ~w(button submit))
  attr(:disabled, :boolean, default: false)
  attr(:rest, :global)
  slot(:inner_block, required: true)

  @spec button(map()) :: Phoenix.LiveView.Rendered.t()
  def button(assigns) do
    ~H"""
    <button type={@type} class={["control", "control--" <> @variant]} disabled={@disabled} {@rest}>
      {render_slot(@inner_block)}
    </button>
    """
  end

  attr(:view, :string, required: true, values: ~w(attention all board))
  attr(:attention_count, :integer, required: true)
  attr(:issue_count, :integer, required: true)
  attr(:target, :any, default: nil)
  slot(:rail)
  slot(:inner_block, required: true)

  @spec issue_views(map()) :: Phoenix.LiveView.Rendered.t()
  def issue_views(assigns) do
    ~H"""
    <div class="issues-panel">
      <div class="issue-filters" role="group" aria-label="Issue view">
        <.button
          :for={{view, label, count} <- [{"attention", "Needs attention", @attention_count}, {"all", "All issues", @issue_count}, {"board", "Board", nil}]}
          variant="filter"
          phx-click="filter"
          phx-value-filter={view}
          phx-target={@target}
          aria-pressed={to_string(@view == view)}
        >
          {label} <span :if={count != nil} class="filter-count numeric">{count}</span>
        </.button>
      </div>
      <div class={["issue-view-layout", @rail != [] && "issue-view-layout--split"]}>
        <div :if={@rail != []} class="issue-view-rail">{render_slot(@rail)}</div>
        <div class="issue-view-results">{render_slot(@inner_block)}</div>
      </div>
    </div>
    """
  end

  attr(:tone, :string, default: "neutral", values: ~w(neutral positive attention danger info))
  slot(:inner_block, required: true)

  @spec badge(map()) :: Phoenix.LiveView.Rendered.t()
  def badge(assigns) do
    ~H"""
    <span class={["badge", "badge--" <> @tone]}>{render_slot(@inner_block)}</span>
    """
  end

  attr(:name, :string, required: true, values: ~w(attention running retry held))

  @spec metric_icon(map()) :: Phoenix.LiveView.Rendered.t()
  def metric_icon(assigns) do
    ~H"""
    <svg class={["metric-icon", "metric-icon--" <> @name]} viewBox="0 0 24 24" aria-hidden="true" fill="none"
      stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
      <path d={icon_path(@name)} />
    </svg>
    """
  end

  defp icon_path("attention"), do: "M12 8v4m0 4h.01M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18Z"
  defp icon_path("running"), do: "M3 12h4l3-6 4 12 3-6h4"
  defp icon_path("retry"), do: "M20 7v5h-5m5 0a8 8 0 1 0-2 5.3"
  defp icon_path("held"), do: "M9 7v10m6-10v10M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18Z"
end
