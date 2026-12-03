defmodule SymphonyElixirWeb.FactoryBoard do
  @moduledoc false

  use Phoenix.Component

  import SymphonyElixirWeb.FactoryComponents
  alias SymphonyElixir.{OperatorBoard, OperatorVerification}
  alias SymphonyElixirWeb.DashboardComponents

  @lane_order ["Backlog", "Todo", "In Progress", "Blocked", "In Review", "Done"]

  @spec present(map() | nil, map(), String.t(), String.t(), String.t()) :: map()
  def present(board, holds, view, milestone, search), do: present(board, holds, view, milestone, search, %{})

  @spec present(map() | nil, map(), String.t(), String.t(), String.t(), map()) :: map()
  def present(board, holds, view, milestone, search, blockers) do
    issues = (board || %{})[:issues] || []
    visible = Enum.filter(issues, &in_milestone?(&1, milestone))
    attention = Enum.filter(visible, &(&1.attention or Map.has_key?(holds, &1.id) or lane(&1, blockers) == "Blocked"))
    needle = search |> String.trim() |> String.downcase()

    results =
      case view do
        "attention" -> attention
        "all" -> Enum.filter(visible, &String.contains?(String.downcase("#{&1.identifier} #{&1.title}"), needle))
        _ -> visible
      end

    groups = Enum.group_by(results, &lane(&1, blockers))
    custom = Map.keys(groups) -- @lane_order
    lanes = Enum.map(@lane_order ++ Enum.sort(custom), &{&1, Map.get(groups, &1, [])})

    progress = OperatorBoard.progress(issues)
    assigned = Enum.filter(issues, &is_nil(&1.milestone)) |> OperatorBoard.progress()

    %{
      results: results,
      lanes: lanes,
      attention_count: length(attention),
      total: length(visible),
      progress: progress,
      milestones: OperatorBoard.milestones(issues),
      unassigned: assigned
    }
  end

  defp lane(item, blockers) do
    cond do
      String.downcase(item.state) == "blocked" -> "Blocked"
      item[:state_type] not in ["completed", "canceled"] and Map.has_key?(blockers, item.id) -> "Blocked"
      true -> item.state
    end
  end

  defp in_milestone?(item, "unassigned"), do: is_nil(item.milestone)
  defp in_milestone?(_item, ""), do: true
  defp in_milestone?(item, id), do: item.milestone && item.milestone.id == id

  attr(:board, :map, default: nil)
  attr(:model, :map, required: true)
  attr(:mode, :string, required: true)
  attr(:milestone, :string, required: true)
  attr(:search, :string, required: true)
  attr(:holds, :map, required: true)
  attr(:deliveries, :map, default: %{})
  attr(:running, :list, required: true)

  attr(:blockers, :map, default: %{})
  attr(:decisions, :map, default: %{})
  attr(:movable, :map, default: %{})
  attr(:move_enabled, :boolean, default: false)
  attr(:moves_pending, :list, default: [])
  attr(:move_result, :string, default: nil)
  attr(:scope_token, :string, default: "")

  @spec board(map()) :: Phoenix.LiveView.Rendered.t()
  def board(assigns) do
    ~H"""
    <section class="board-view" aria-label="Issue board">
      <div class="board-tools">
        <div>
          <h2>Issues</h2>
          <p :if={@board && @board.updated_at} class="meta">{@model.progress.done} of {@model.progress.total} issues done</p>
          <p :if={@board && @board.updated_at} class="meta">Linear checked <time id="factory-board-time" phx-hook="LocalTime" datetime={@board.updated_at} title={@board.updated_at}>{@board.updated_at}</time></p>
        </div>
        <button type="button" class="button" phx-click="refresh_board" disabled={@board && @board.refreshing} phx-disable-with="Refreshing…">
          Refresh board
        </button>
      </div>
      <p :if={@board && @board.error} class="notice factory-board-stale" role="status">
        {if @board.updated_at, do: "Project board stale · Showing the last successful update", else: @board.error}
      </p>
      <div :if={@board && @board.updated_at} class="milestone-grid" role="group" aria-label="Filter by milestone">
        <.milestone id="" name="All milestones" done={@model.progress.done} total={@model.progress.total} selected={@milestone} />
        <.milestone :for={milestone <- @model.milestones} id={milestone.id} name={milestone.name}
          done={milestone.done} total={milestone.total} date={milestone.target_date} selected={@milestone} />
        <.milestone id="unassigned" name="Unassigned" done={@model.unassigned.done} total={@model.unassigned.total} selected={@milestone} />
      </div>
      <div class="board-tools">
        <div class="board-nav" role="group" aria-label="Issue view">
          <button :for={{mode, name, count} <- [{"attention", "Needs attention", @model.attention_count}, {"all", "All issues", @model.total}, {"board", "Board", nil}]}
            type="button" class="button" phx-click="board_mode" phx-value-mode={mode} aria-pressed={to_string(@mode == mode)}>
            {name}<span :if={count != nil && @board && @board.updated_at} class="roster-count">{count}</span>
          </button>
        </div>
        <form :if={@mode == "all"} id="factory-board-search" phx-change="board_search">
          <label class="search">
            <.icon name="search" size={16} /><span class="sr-only">Search issues</span>
            <input name="search" type="search" value={@search} maxlength="120" phx-debounce="200" placeholder="Issue ID or title" />
          </label>
        </form>
      </div>
      <p :if={@move_result} id="factory-board-move-result" class="notice" role="status">{@move_result}</p>
      <p :if={@mode == "board" && !@move_enabled && map_size(@movable) > 0} class="notice">
        Moving issues requires a current Linear board and a controller that supports Board moves.
      </p>
      <p :if={@model.results == []} class="panel panel-empty" role="status">{empty_label(@board, @mode, @search)}</p>
      <.lanes :if={@mode == "board" && @board && @board.updated_at} lanes={@model.lanes} holds={@holds} deliveries={@deliveries} running={@running}
        blockers={@blockers} decisions={@decisions} movable={@movable} move_enabled={@move_enabled} moves_pending={@moves_pending} scope_token={@scope_token} />
      <div :if={@mode != "board" && @model.results != []} class="panel table-wrap" role="region" aria-label="Project issues" tabindex="0">
        <table>
          <thead><tr><th scope="col">Issue</th><th scope="col">Linear status</th><th scope="col">Saved work</th><th scope="col">Milestone</th></tr></thead>
          <tbody>
            <tr :for={item <- @model.results}>
              <td class="board-table-title">
                <button type="button" class="text-action board-row-title" phx-click="open_issue" phx-value-issue={item.identifier} aria-haspopup="dialog" id={"board-row-#{item.id}"}>
                  <code class="mono">{item.identifier}</code><strong>{item.title}</strong>
                </button>
              </td>
              <td><DashboardComponents.badge>{item.state}</DashboardComponents.badge></td>
              <td class="board-table-title">
                <.status :if={@deliveries[item.id]["reason"] == "native_delivery"} state="working" label="Finishing delivery" />
                <.status :if={@holds[item.id] && !active?(item.id, @running)} state="waiting" label="Held" />
                <.status :if={active?(item.id, @running)} state="working" label="Active session" />
                <span>{item.stage || "—"}</span>
              </td>
              <td>{if item.milestone, do: item.milestone.name, else: "Unassigned"}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
    """
  end

  attr(:lanes, :list, required: true)
  attr(:holds, :map, default: %{})
  attr(:deliveries, :map, default: %{})
  attr(:running, :list, default: [])
  attr(:blockers, :map, default: %{})
  attr(:decisions, :map, default: %{})
  attr(:movable, :map, default: %{})
  attr(:move_enabled, :boolean, default: false)
  attr(:moves_pending, :list, default: [])
  attr(:scope_token, :string, default: "")

  @spec lanes(map()) :: Phoenix.LiveView.Rendered.t()
  def lanes(assigns) do
    ~H"""
    <div class="issue-board" aria-label="Issue board by status">
      <section :for={{state, items} <- @lanes} class="board-lane" aria-label={state}>
        <div class="lane-title"><h3>{state} <span class="roster-count">{length(items)}</span></h3></div>
        <p :if={items == []} class="lane-empty">No issues</p>
        <article :for={item <- items} class="board-card">
          <button class="board-card-open" type="button" phx-click="open_issue" phx-value-issue={item.identifier}
            aria-haspopup="dialog" id={"board-card-#{item.id}"}>
            <span class="board-card-top"><code class="mono">{item.identifier}</code><span class="issue-priority">{priority(item.priority)}</span></span>
            <strong>{item.title}</strong>
            <span :if={state == "Blocked" && item.state != "Blocked"} class="meta">Linear · {item.state}</span>
            <span :if={item.stage} class="meta">{item.stage}</span>
            <span :if={item.milestone} class="milestone-tag">{item.milestone.name}</span>
            <span :if={@blockers[item.id]} class="board-run-tag">{@blockers[item.id]}</span>
            <span :if={@deliveries[item.id]["reason"] == "native_delivery"} class="board-run-tag">Finishing delivery</span>
            <span :if={@holds[item.id] && !active?(item.id, @running) && !@blockers[item.id]} class="board-run-tag">Held</span>
            <span :if={active?(item.id, @running) && !@blockers[item.id]} class="board-run-tag">Active session</span>
          </button>
          <button :if={@movable[item.id]} type="button" class="button board-card-action"
            phx-click="move_board_issue" phx-value-id={item.id} phx-value-revision={item.revision} phx-value-scope={@scope_token}
            disabled={!@move_enabled || item.id in @moves_pending} aria-label={"Move to Todo · #{item.identifier}"} phx-disable-with="Checking Linear…">
            {if item.id in @moves_pending, do: "Checking Linear…", else: "Move to Todo"}
          </button>
          <button :if={@decisions[item.id]} type="button" class="button board-card-action"
            phx-click="open_board_request" phx-value-issue={item.identifier} phx-value-scope={@scope_token}
            aria-haspopup="dialog" aria-label={"#{@decisions[item.id]} · #{item.identifier}"}>
            {@decisions[item.id]}
          </button>
        </article>
      </section>
    </div>
    """
  end

  defp active?(id, runs), do: Enum.any?(runs, &(&1.issue_id == id))

  defp empty_label(nil, _mode, _search), do: "Loading issues…"
  defp empty_label(%{updated_at: nil, error: nil}, _mode, _search), do: "Loading issues…"
  defp empty_label(%{updated_at: nil}, _mode, _search), do: "Project issues unavailable."
  defp empty_label(_board, "attention", _search), do: "No issues need attention in this scope."
  defp empty_label(_board, "all", search) when search != "", do: "No issues match your search."
  defp empty_label(_board, _mode, _search), do: "No issues in this milestone."

  attr(:id, :string, required: true)
  attr(:name, :string, required: true)
  attr(:done, :integer, required: true)
  attr(:total, :integer, required: true)
  attr(:date, :string, default: nil)
  attr(:selected, :string, required: true)

  defp milestone(assigns) do
    ~H"""
    <button class="panel milestone" type="button" phx-click="board_milestone" phx-value-milestone={@id} aria-pressed={to_string(@id == @selected)}>
      <span class="milestone-top"><.icon name="flag" size={16} /><strong>{@name}</strong><small>{@done}/{@total} done</small></span>
      <progress :if={@total > 0} value={@done} max={@total} aria-label={"#{@name} progress"}></progress>
      <small :if={@date}>Target {@date}</small>
    </button>
    """
  end

  attr(:item, :map, required: true)
  attr(:run, :map, default: nil)
  attr(:hold, :map, default: nil)
  attr(:board, :map, required: true)
  attr(:payload, :map, default: nil)
  attr(:inspection, :map, default: nil)
  attr(:history, :map, required: true)
  attr(:confirm_stop, :string, default: nil)
  attr(:writable, :boolean, required: true)
  attr(:project_profile, :boolean, required: true)
  attr(:request, :map, default: nil)
  attr(:base, :string, required: true)
  attr(:action_notices, :map, default: %{})
  attr(:prior_requests, :list, default: [])
  attr(:busy, :list, default: [])
  attr(:recovery_draft, :map, default: %{})
  attr(:scope_token, :string, default: "")
  attr(:saved_work, :boolean, default: false)
  slot(:external_run)

  @spec drawer(map()) :: Phoenix.LiveView.Rendered.t()
  def drawer(assigns) do
    assigns =
      assign(assigns,
        review_token: if(assigns.project_profile, do: OperatorBoard.review_token(assigns.hold)),
        host_reason: host_reason(assigns),
        legacy_reason: legacy_reason(assigns),
        receipt_label: receipt_label(assigns.item.verification, assigns.board, assigns.item.id),
        verify_error: verification_error(assigns.board, assigns.item.id),
        delivery: get_in(assigns.payload, [:operator, :deliveries, assigns.item.id]),
        saved_instruction: get_in(assigns.payload, [:operator, :instructions, assigns.item.id]),
        waiting_for_owner: waiting_for_owner?(assigns.run, assigns.request)
      )

    ~H"""
    <.dialog id={"factory-issue-#{@item.id}"} title="Issue details" type="issue" close="close_issue">
      <article class="issue-sheet">
        <div class="issue-identity">
          <div class="issue-kicker">
            <code class="issue-key mono">{@item.identifier}</code>
            <DashboardComponents.badge>{@item.state}</DashboardComponents.badge>
            <span class="issue-priority">{priority(@item.priority)}</span>
          </div>
          <h3 class="issue-title">{@item.title}</h3>
          <dl class="issue-facts">
            <dt>Milestone</dt><dd>{if @item.milestone, do: @item.milestone.name, else: "Unassigned"}</dd>
            <dt :if={@item.url}>Issue tracker</dt>
            <dd :if={@item.url}><a class="issue-source" href={@item.url} target="_blank" rel="noopener noreferrer">Open in Linear <.icon name="arrow" size={14} /></a></dd>
          </dl>
        </div>
        <section class="issue-checkpoint">
          <div class="issue-section-head"><.icon name="flag" size={17} /><h4>Saved checkpoint</h4></div>
          <p class="issue-checkpoint-summary">{@item.stage || "No saved checkpoint."}</p>
          <p :if={@item.blocker} class="issue-note"><strong>Saved blocker</strong><br />{@item.blocker}</p>
          <div class="issue-next"><strong>Next action</strong><p class="issue-note">{@item.next_action || "No saved next action."}</p></div>
          <div class="issue-section-head">
            <strong class="meta">Current host verification</strong>
            <.status state={elem(@receipt_label, 0)} label={elem(@receipt_label, 1)} />
          </div>
          <p :if={@item.verification && @item.verification["status"] == "stale"} class="issue-empty">Source changed after verification. Run the host check again.</p>
        </section>
        <.request_strip :if={@request} request={@request} />
        <.evidence :if={@prior_requests != []} id={"factory-owner-history-#{@item.id}"} label="Other owner requests" icon="log">
          <.request_strip :for={request <- @prior_requests} request={request} />
        </.evidence>
        {render_slot(@external_run)}
        <section :if={@external_run == []} class="issue-run">
          <div class="issue-section-head">
            <.icon name="activity" size={18} /><h4>Current run</h4>
            <span class="issue-pill status-pill">
              <.status :if={!@run && @hold} state="waiting" label="Held" />
              <.status :if={!@run && @delivery} state={if @delivery["reason"] == "delivered", do: "completed", else: "working"}
                label={if @delivery["reason"] == "delivered", do: "Completed", else: "Finishing delivery"} />
              <.status :if={@run && @waiting_for_owner} state="waiting" label="Waiting for owner" />
              <.status :if={@run && !@waiting_for_owner} state="working" label="Running" />
            </span>
          </div>
          <p :if={!@run && @delivery} class="issue-empty">{@delivery["detail"]}</p>
          <p :if={!@run && !@hold && !@delivery} class="issue-empty">No active run for this issue.</p>
          <p :if={!@run && @hold} class="issue-empty">{hold_reason(@hold)}</p>
          <p :if={@waiting_for_owner && @hold} class="issue-empty">A protective hold prevents another attempt while the owner request is open.</p>
          <p :if={@run && @run.last_message} class="issue-run-event">{@run.last_message}</p>
          <p :if={@run && @run.session_id} class="issue-session-id">Codex session <code>{@run.session_id}</code></p>
          <.link :if={@run && @run[:attempt_id]} patch={path(@base, "overview", %{session: @run.attempt_id, session_issue: @item.identifier})} class="issue-source">Open session workflow</.link>
          <button :if={@writable && @run && @run[:attempt_id] && !@confirm_stop} class="button issue-stop" type="button" phx-click="ask_stop"
            phx-value-attempt={@run.attempt_id} phx-value-scope={@scope_token} disabled={:stop in @busy}>
            {if :stop in @busy, do: "Stopping…", else: "Stop current run"}
          </button>
          <div :if={@writable && @run && @confirm_stop && @confirm_stop == @run[:attempt_id]} class="issue-confirm">
            <strong>Stop this run?</strong>
            <p>Symphony pauses intake, stops attempt <code>{@confirm_stop}</code> and holds this issue. Saved work remains available.</p>
            <div class="issue-confirm-actions">
              <button type="button" class="button issue-stop-confirm" phx-click="stop" phx-value-attempt={@confirm_stop}
                phx-value-scope={@scope_token} phx-disable-with="Stopping…">Confirm stop</button>
              <button type="button" class="button" phx-click="cancel_stop">Cancel</button>
            </div>
          </div>
          <p :if={@action_notices[:stop]} class="issue-result factory-result" role="status" tabindex="-1" data-dialog-result>
            {@action_notices.stop}
          </p>
        </section>

        <section id="factory-saved-work" class="issue-evidence" aria-label="Saved work and evidence"
          tabindex="-1" data-dialog-initial-focus={if @saved_work, do: "saved-work"}>
          <.history item={@item} history={@history} base={@base} />
          <.evidence id={"factory-dependencies-#{@item.id}"} label="Dependencies" icon="branch" meta={if @item.dependencies != [], do: "#{length(@item.dependencies)}"}>
            <p :if={@item.dependencies == []} class="issue-empty">No dependencies in the current board snapshot.</p>
            <p :if={@item.dependencies_incomplete} class="issue-empty">Linear returned an incomplete dependency list.</p>
            <ul :if={@item.dependencies != []} class="issue-records">
              <li :for={dependency <- @item.dependencies}><a :if={dependency.url} href={dependency.url} target="_blank" rel="noopener noreferrer">{dependency.identifier}</a>
                <code :if={!dependency.url}>{dependency.identifier}</code><span class="meta">{dependency.state || "Status unavailable"}</span></li>
            </ul>
          </.evidence>
          <.evidence id={"factory-verification-#{@item.id}"} label="Verification output" icon="check-circle" meta={elem(@receipt_label, 1)}
            open={@item.host_receipt_required}>
            <p :if={!@item.verification} class="issue-empty">No host verification receipt for this issue.</p>
            <dl :if={@item.verification} class="issue-facts">
              <dt :if={@item.verification["finished_at"]}>Checked</dt><dd :if={@item.verification["finished_at"]}><time datetime={@item.verification["finished_at"]}>{@item.verification["finished_at"]}</time></dd>
              <dt :if={@item.verification["source_sha256"]}>Source</dt><dd :if={@item.verification["source_sha256"]}><code>{@item.verification["source_sha256"]}</code></dd>
              <dt :if={@item.verification["status"] == "stale"}>Status</dt><dd :if={@item.verification["status"] == "stale"}>Source changed since the verified check.</dd>
            </dl>
            <pre :if={@item.verification && @item.verification["output"]} class="issue-output" tabindex="0">{@item.verification["output"]}</pre>
            <button :if={@writable} type="button" class="button" phx-click="verify" phx-value-revision={@item.revision}
              phx-value-issue_id={@item.id} phx-value-scope={@scope_token} disabled={@host_reason != nil || :verify in @busy} aria-describedby="factory-host-guard"
              phx-disable-with="Starting check…">{if :verify in @busy, do: "Starting check…", else: "Run host E2E"}</button>
            <p id="factory-host-guard" class="meta">{@host_reason}</p>
            <p :if={@verify_error} class="factory-result" role="status" tabindex="-1" data-dialog-result>{@verify_error}</p>
            <p :if={@action_notices[:verify] && !@verify_error} class="factory-result" role="status" tabindex="-1" data-dialog-result>{@action_notices.verify}</p>
          </.evidence>
          <.evidence id={"factory-instructions-#{@item.id}"} label="Saved instructions" icon="log">
            <p :if={!@saved_instruction} class="issue-empty">No saved instruction.</p>
            <p :if={@saved_instruction} class="issue-note">{@saved_instruction}</p>
            <form :if={@writable} id={"factory-instruction-form-#{@item.id}"} class="factory-data-field" phx-submit="save_instruction">
              <label for="factory-instruction-text">Instruction for the next turn</label>
              <textarea id="factory-instruction-text" name="text" rows="3" maxlength="8000" required>{@saved_instruction}</textarea>
              <input type="hidden" name="issue_id" value={@item.id} />
              <input type="hidden" name="scope" value={@scope_token} />
              <button type="submit" class="button" disabled={:instruction in @busy} phx-disable-with="Saving…">
                {if :instruction in @busy, do: "Saving…", else: "Save instruction"}
              </button>
            </form>
            <p :if={@action_notices[:instruction]} class="factory-result" role="status" tabindex="-1" data-dialog-result>{@action_notices.instruction}</p>
          </.evidence>
          <.evidence id={"factory-changes-#{@item.id}"} label="Saved workspace changes" icon="branch">
            <button :if={@item.workspace} class="button" type="button" phx-click="inspect_changes"
              phx-value-scope={@scope_token} phx-disable-with="Loading…">Read saved changes</button>
            <p :if={!@item.workspace} class="issue-empty">No verified local workspace.</p>
            <pre :if={@inspection && @inspection.kind == :changes} class="issue-output" tabindex="0">{@inspection.content}</pre>
          </.evidence>
          <.evidence id={"factory-artifacts-#{@item.id}"} label="Registered artifacts" icon="layers">
            <p :if={@item.artifacts == []} class="issue-empty">No registered artifacts.</p>
            <ul :if={@item.artifacts != []} class="issue-records">
              <li :for={name <- @item.artifacts}><button class="text-action" type="button" phx-click="inspect_artifact"
                phx-value-name={name} phx-value-scope={@scope_token}>{name}</button></li>
            </ul>
            <p :if={@action_notices[:artifact]} class="factory-result" role="status" tabindex="-1" data-dialog-result>{@action_notices.artifact}</p>
            <p :if={@inspection && @inspection.kind == :artifact}><strong>{@inspection.name}</strong></p>
            <pre :if={@inspection && @inspection.kind == :artifact} class="issue-output" tabindex="0">{@inspection.content}</pre>
          </.evidence>
          <.evidence id={"factory-workpad-#{@item.id}"} label="Workpad" icon="book">
            <p :if={@item.comments_incomplete} class="issue-empty">Linear returned an incomplete Workpad.</p>
            <p :if={@item.workpad in ["", nil]} class="issue-empty">No saved Workpad.</p>
            <p :if={@item.workpad_updated_at} class="meta">Updated <time datetime={@item.workpad_updated_at}>{@item.workpad_updated_at}</time></p>
            <pre :if={@item.workpad not in ["", nil]} class="issue-output" tabindex="0">{@item.workpad}</pre>
          </.evidence>
        </section>

        <.evidence :if={@writable && (@review_token || (!@project_profile && @item.state_type == "backlog"))}
          id={"factory-recovery-#{@item.id}"} label={if @review_token, do: "Queue another run", else: "Return to Todo"} icon="play">
          <form id={"factory-recovery-form-#{@item.id}"} phx-submit="issue_recovery" phx-change="recovery_draft" class="factory-data-field">
            <input type="hidden" name="issue_id" value={@item.id} />
            <input type="hidden" name="revision" value={@item.revision} />
            <input :if={@review_token} type="hidden" name="hold_id" value={@review_token} />
            <input type="hidden" name="scope" value={@scope_token} />
            <p :if={!@review_token && @item.host_receipt_required && !passed?(@item)} class="meta">A current passed host receipt is required.</p>
            <label for="factory-recovery-note">{if @review_token, do: "Note for the next run", else: "What changed since the checkpoint?"}</label>
            <textarea id="factory-recovery-note" name="note" rows="3" maxlength="8000" required={!@review_token}
              phx-debounce="150">{@recovery_draft["note"]}</textarea>
            <label><input type="checkbox" name="confirmed" value="yes" required checked={@recovery_draft["confirmed"] == "yes"} /> {if @review_token, do: "I reviewed the saved work", else: "I resolved the saved blocker"}</label>
            <button type="submit" class="button" disabled={:requeue_hold in @busy || :return_to_todo in @busy ||
              if(@review_token, do: @board.error != nil || @run != nil, else: @legacy_reason != nil)}
              aria-describedby="factory-recovery-guard" phx-disable-with="Checking…">{if @review_token, do: "Queue another run", else: "Confirm return to Todo"}</button>
            <p :if={:requeue_hold in @busy || :return_to_todo in @busy} role="status" class="meta">Checking recovery guards…</p>
            <p id="factory-recovery-guard" class="meta">{if @review_token, do: "The next run uses this issue's registered worktree.", else: @legacy_reason}</p>
          </form>
        </.evidence>
        <p :if={@action_notices[:recover]} id={"factory-recovery-result-#{@item.id}"} class="issue-result factory-result"
          role="status" tabindex="-1" data-dialog-result>{@action_notices.recover}</p>
        <p :if={!@writable} class="meta">Read-only</p>
      </article>
    </.dialog>
    """
  end

  attr(:item, :map, required: true)
  attr(:history, :map, required: true)
  attr(:base, :string, required: true)

  defp history(assigns) do
    ~H"""
    <.evidence id={"factory-history-#{@item.id}"} label="Session history" icon="clock" meta={"#{length(@history.runs)} saved"}>
      <div class="issue-history">
        <p :if={@history.error} class="issue-empty" role="status">{@history.error}</p>
        <p :if={@history.runs == [] && !@history.error} class="issue-empty">No saved sessions for this issue.</p>
        <form :if={@history.runs != []} id={"factory-history-run-form-#{@item.id}"} phx-change="history_run">
          <label class="issue-run-picker">Run
            <select name="run">
              <option :for={run <- @history.runs} value={run.id} selected={run.id == @history.run_id}>{run.started_at} · {String.capitalize(run.status)}</option>
            </select>
          </label>
        </form>
        <.link :if={@history.run_id} patch={path(@base, "overview", %{session: @history.run_id, session_issue: @item.identifier})}>Inspect saved workflow</.link>
        <form :if={@history.run_id} id={"factory-history-kind-form-#{@item.id}"} phx-change="history_kind">
          <label class="issue-run-picker">Event type
            <select name="kind">
              <option :for={kind <- ~w(all lifecycle message command tool checkpoint error)} value={kind} selected={kind == @history.kind}>{String.capitalize(kind)}</option>
            </select>
          </label>
        </form>
        <p :if={@history.run_id && @history.events == [] && !@history.error} class="issue-empty">No retained events match.</p>
        <p :if={@history.truncated} class="issue-empty">Older events were removed by retention.</p>
        <ol :if={@history.events != []} class="issue-timeline">
          <li :for={event <- @history.events} id={"factory-history-event-#{@history.run_id}-#{event.id}"}>
            <time class="factory-evidence-time" datetime={event.at}>{event.at}</time>
            <p><strong>{event.title}</strong> · <span class="meta">{String.capitalize(event.kind)}</span></p>
            <.evidence :if={event.text != "" && event.text != nil} id={"factory-history-content-#{@history.run_id}-#{event.id}"} label="Details" icon="log">
              <p class="issue-note">{event.text}</p>
            </.evidence>
          </li>
        </ol>
        <button :if={@history.more} class="button" type="button" phx-click="history_older">Load older events</button>
      </div>
    </.evidence>
    """
  end

  defp priority(1), do: "Urgent"
  defp priority(2), do: "High"
  defp priority(3), do: "Normal"
  defp priority(4), do: "Low"
  defp priority(_), do: "No priority"

  defp waiting_for_owner?(%{attempt_id: attempt}, %{attempt_id: attempt, delivery: :live, status: :open}) when is_binary(attempt),
    do: true

  defp waiting_for_owner?(_run, _request), do: false

  defp hold_reason(%{"detail" => detail}) when is_binary(detail), do: detail
  defp hold_reason(%{"reason" => "awaiting_review"}), do: "The prior run is held for review."
  defp hold_reason(_), do: "The scheduler holds this issue."

  defp host_reason(assigns) do
    cond do
      !OperatorVerification.available?() -> "This profile has no fixed host verification command."
      assigns.board[:verifying] -> "Host verification is running."
      assigns.board[:error] -> "Refresh the project board first."
      !assigns.item.workspace -> "The issue needs a verified local workspace."
      !get_in(assigns.payload, [:operator, :paused]) -> "Pause intake first."
      assigns.payload[:running] != [] -> "Wait for active runs to finish."
      true -> nil
    end
  end

  defp legacy_reason(assigns) do
    item = assigns.item

    cond do
      assigns.board[:error] -> "Refresh the project board first."
      item.comments_incomplete -> "Refresh the incomplete Workpad first."
      item.workpad in ["", nil] -> "A saved Workpad is required."
      item.host_receipt_required && !passed?(item) -> "A current passed host verification is required."
      true -> host_reason_for_recovery(assigns)
    end
  end

  defp host_reason_for_recovery(assigns) do
    cond do
      assigns.board[:verifying] -> "Wait for the host verification to finish."
      !assigns.item.workspace -> "The issue needs a verified local workspace."
      !get_in(assigns.payload, [:operator, :paused]) -> "Pause intake first."
      assigns.payload[:running] != [] -> "Wait for active runs to finish."
      true -> nil
    end
  end

  defp passed?(item), do: match?(%{"status" => "passed"}, item.verification)

  defp receipt_label(_receipt, %{verifying_issue: id}, id), do: {"working", "Running"}
  defp receipt_label(%{"status" => "passed"}, _board, _id), do: {"complete", "Passed"}
  defp receipt_label(%{"status" => "failed"}, _board, _id), do: {"failed", "Failed"}
  defp receipt_label(%{"status" => "stale"}, _board, _id), do: {"waiting", "Stale"}
  defp receipt_label(%{"status" => "interrupted"}, _board, _id), do: {"interrupted", "Interrupted"}
  defp receipt_label(_, _, _), do: {"unknown", "Unavailable"}

  defp verification_error(%{verification_error: id, verification_code: :stale_target}, id), do: "The issue changed while the host check was starting."
  defp verification_error(%{verification_error: id, verification_code: :verification_receipt_write_failed}, id), do: "The host could not save the verification receipt."
  defp verification_error(%{verification_error: id}, id), do: "The host check was interrupted or could not finish."
  defp verification_error(_board, _id), do: nil
end
