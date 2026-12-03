defmodule SymphonyElixirWeb.FactoryAnalytics do
  @moduledoc false

  use Phoenix.Component
  import SymphonyElixirWeb.FactoryComponents

  attr(:metrics, :map, default: nil)
  attr(:period, :integer, required: true)
  attr(:payload, :map, default: nil)

  @spec analytics(map()) :: Phoenix.LiveView.Rendered.t()
  def analytics(assigns) do
    metrics = assigns.metrics || %{}
    days = metrics[:days] || []
    totals = metrics[:totals] || %{}
    max_tokens = Enum.reduce(days, 1, fn day, peak -> max(peak, total_tokens(day)) end)
    attempts = Enum.reduce(days, 1, fn day, peak -> max(peak, total_finished(day)) end)
    observed_days = Enum.count(days, &(&1.coverage != :missing))
    pace = pace_average(observed_days, totals)

    assigns =
      assign(assigns, %{
        days: days,
        totals: totals,
        max_tokens: max_tokens,
        attempts: attempts,
        observed_days: observed_days,
        pace: pace
      })

    ~H"""
    <div class="view">
      <p :if={!@metrics} class="panel panel-empty" role="status">Loading project analytics…</p>
      <p :if={@metrics && @metrics.health == :degraded} class="notice" role="status">Metrics collection interrupted · Showing the last saved coverage.</p>
      <div :if={@metrics && @metrics.health == :unavailable} class="panel" aria-label="Live runtime counters">
        <div class="panel-head"><div><h2>Daily history unavailable</h2><p>{unavailable_reason(@metrics.code)}</p></div></div>
        <div class="metric-strip">
          <.metric label="Live input tokens" value={get_in(@payload, [:codex_totals, :input_tokens])} icon="token" />
          <.metric label="Live output tokens" value={get_in(@payload, [:codex_totals, :output_tokens])} icon="token" />
        </div>
      </div>
      <%
        available = @metrics && @metrics.health != :unavailable
        has_days = @observed_days > 0
      %>
      <div :if={available} class="factory-coverage meta" aria-label="Collection boundaries">
        <span :if={@metrics.collection_started_at}>Collection began <time datetime={@metrics.collection_started_at}>{utc_time(@metrics.collection_started_at)}</time></span>
        <span :if={@metrics.coverage_through}>Observed through <time datetime={@metrics.coverage_through}>{utc_time(@metrics.coverage_through)}</time></span>
        <span :if={!has_days}>No data collected in this window.</span>
      </div>
      <section :if={available} class="metric-strip" aria-label="Analytics metrics">
        <.metric label="Recorded input tokens" value={@totals[:input_tokens]} icon="token" note={"#{@period} UTC dates"} />
        <.metric label="Recorded output tokens" value={@totals[:output_tokens]} icon="token" note={"#{@period} UTC dates"} />
        <.metric label="Completed rate" value={rate(@totals[:success_rate])} icon="check-circle" note="Dated finished attempts" />
        <.metric label="Median duration" value={duration(@totals[:median_duration_seconds])} icon="clock" note="Dated finished attempts" />
      </section>
      <div :if={available} class="analytics-grid">
        <section class="panel">
          <div class="panel-head"><div><h2>Token usage</h2><p>Recorded Codex totals · Last {@period} UTC dates</p></div></div>
          <div class="chart-body">
            <div class="chart-legend">
              <span class="legend-key"><i class="swatch input-fill"></i>Recorded input</span>
              <span class="legend-key"><i class="swatch output-fill"></i>Recorded output</span>
            </div>
            <div class={["plot factory-utc-bars", @period == 14 && "dense"]} aria-label="Daily recorded tokens">
              <div class="axis" aria-hidden="true"><span>{@max_tokens}</span><span :if={@max_tokens > 1}>{div(@max_tokens, 2)}</span><span>0</span></div>
              <div class="plot-columns" style={"--columns: #{max(1, length(@days))}"}>
                <div :for={day <- @days} class="plot-cell" data-coverage={day.coverage} tabindex="0" aria-label={token_label(day)}>
                  <span class="bar-track" aria-hidden="true">
                    <span class="bar input-fill" style={height(day.input_tokens, @max_tokens)}></span>
                    <span class="bar output-fill" style={height(day.output_tokens, @max_tokens)}></span>
                  </span>
                  <span class="x-label" aria-hidden="true">{day_label(day.date)}</span>
                  <span class="chart-tooltip" aria-hidden="true">{token_label(day)}</span>
                </div>
              </div>
            </div>
            <p class="meta">Partial dates can include catch-up totals received that day. No data collected marks a coverage gap.</p>
          </div>
        </section>
        <section class="panel">
          <div class="panel-head"><div><h2>Run outcomes</h2><p>Dated runtime attempts</p></div></div>
          <div class="outcomes">
            <div :if={(@totals[:finished] || 0) > 0} class="outcome-bar" aria-hidden="true">
              <span class="success-fill" style={width(@totals.completed, @totals.finished)}></span>
              <span class="failure-fill" style={width(@totals.failed, @totals.finished)}></span>
              <span class="waiting-fill" style={width(@totals.interrupted, @totals.finished)}></span>
            </div>
            <div :for={{label, key} <- [{"Completed", :completed}, {"Failed", :failed}, {"Interrupted", :interrupted}]} class="outcome-row">
              <span>{label}</span><strong>{if has_days, do: @totals[key], else: "—"}</strong>
            </div>
          </div>
        </section>
      </div>
      <div :if={available} id="analytics-pace">
        <section class="panel pace-card" aria-labelledby="factory-pace-title">
          <h3 id="factory-pace-title"><.icon name="activity" size={16} />Delivery pace</h3>
          <div class="pace-number">{@pace}<small>runs / day</small></div>
          <div class="pace-chart" aria-label="Daily finished attempts">
            <div :for={day <- @days} class="factory-pace-day plot-cell" data-coverage={day.coverage} tabindex="0" aria-label={pace_label(day)}>
              <span aria-hidden="true" style={height(total_finished(day), @attempts)}></span>
              <span class="chart-tooltip" aria-hidden="true">{pace_label(day)}</span>
            </div>
          </div>
          <p>{if has_days, do: "#{@totals[:finished]} finished runs across #{@observed_days} observed UTC dates", else: "No data collected for this period."}</p>
        </section>
      </div>
      <section :if={available} class="panel">
        <div class="panel-head"><h2 id="factory-daily-breakdown">Daily breakdown</h2></div>
        <div class="table-wrap" role="region" aria-labelledby="factory-daily-breakdown" tabindex="0">
          <table>
            <thead><tr>
              <th scope="col">Date (UTC)</th><th scope="col">Coverage</th><th scope="col">Recorded input</th><th scope="col">Recorded output</th>
              <th scope="col">Completed</th><th scope="col">Failed</th><th scope="col">Interrupted</th>
            </tr></thead>
            <tbody>
              <tr :for={day <- @days}>
                <th scope="row"><time datetime={day.date}>{day.date}</time></th>
                <td>{coverage(day.coverage)}</td><td>{value(day.input_tokens)}</td><td>{value(day.output_tokens)}</td>
                <td>{value(day.completed)}</td><td>{value(day.failed)}</td><td>{value(day.interrupted)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>
      <section :if={available && @metrics.undated_interruptions != []} class="panel">
        <div class="panel-head"><div><h2>Finish time unknown</h2><p>Interruptions with no recorded finish time</p></div></div>
        <ul class="factory-undated">
          <li :for={interruption <- @metrics.undated_interruptions}>
            <span :if={interruption.last_activity_at}>Last activity <time datetime={interruption.last_activity_at}>{utc_time(interruption.last_activity_at)}</time></span>
            <span :if={interruption.recovered_at}>Recovered <time datetime={interruption.recovered_at}>{utc_time(interruption.recovered_at)}</time></span>
          </li>
        </ul>
      </section>
    </div>
    """
  end

  defp unavailable_reason(:unbound_project), do: "Daily collection requires a bound project profile."
  defp unavailable_reason(_), do: "The metrics collector is unavailable."

  defp rate(value) when is_number(value), do: "#{Float.round(value * 100.0, 1)}%"
  defp rate(_), do: nil
  defp duration(value) when is_number(value) and value > 0 and value < 0.1, do: "<0.1 s"
  defp duration(value) when is_number(value), do: "#{Float.round(value * 1.0, 1)} s"
  defp duration(_), do: nil
  defp coverage(:complete), do: "Complete"
  defp coverage(:partial), do: "Partial"
  defp coverage(_), do: "No data collected"
  defp value(nil), do: "—"
  defp value(value), do: value
  defp height(value, max), do: "height: #{(value || 0) / max * 100}%"
  defp width(value, max), do: "width: #{value / max * 100}%"
  defp day_label(<<_year::binary-size(5), short::binary>>), do: short

  defp token_label(day), do: "#{day.date} · #{coverage(day.coverage)} · Input #{value(day.input_tokens)} · Output #{value(day.output_tokens)}"
  defp pace_average(0, _totals), do: "—"
  defp pace_average(days, totals), do: Float.round((totals[:finished] || 0) / days, 1)
  defp total_tokens(day), do: (day.input_tokens || 0) + (day.output_tokens || 0)
  defp total_finished(day), do: (day.completed || 0) + (day.failed || 0) + (day.interrupted || 0)
  defp pace_label(day), do: "#{day.date} · #{coverage(day.coverage)} · Completed #{value(day.completed)} · Failed #{value(day.failed)} · Interrupted #{value(day.interrupted)}"
end
