defmodule SymphonyElixirWeb.FactoryBoardAnalyticsSettingsTest do
  use ExUnit.Case

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias SymphonyElixir.{PathSafety, ProjectMetrics, WorkflowStore}
  alias SymphonyElixirWeb.{FactoryAnalytics, FactoryBoard, FactorySettings}

  @at "2026-11-17T23:58:00Z"
  @recovered "2026-11-18T00:05:00Z"
  @issue "LAB-1"

  test "analytics renders the recorded UTC dates, outcome denominator and elapsed duration from the store" do
    %{server: server, clock: clock} = start_analytics_fixture()
    start_at = ~U[2026-11-17 11:00:00Z]
    set_time(clock, start_at)

    outcomes = [{1, :completed}, {2, :completed}, {30, :completed}, {31, :completed}, {59, :failed}, {60, :interrupted}]

    for {seconds, outcome} <- outcomes do
      id = "attempt-#{seconds}"
      at = ProjectMetrics.now(server)
      assert :ok = ProjectMetrics.start_attempt(%{id: id, project_id: "lab", issue_id: @issue}, at, server)
      assert :ok = ProjectMetrics.bind_thread(id, "thread-#{seconds}", :fresh, at, server)
      usage = if seconds == 1, do: %{"inputTokens" => 80, "outputTokens" => 20}, else: %{"inputTokens" => 0, "outputTokens" => 0}
      assert :ok = ProjectMetrics.observe(id, "thread-#{seconds}", :fresh, usage, at, server)
      finish_at = DateTime.add(at, seconds)
      set_time(clock, finish_at)
      assert :ok = ProjectMetrics.finish_attempt(id, outcome, finish_at, server)
    end

    recover_without_finish(server, clock)

    for period <- [7, 14] do
      html = analytics(ProjectMetrics.window(period, server), period)
      assert length(Floki.find(html, "table tbody tr")) == period
      assert length(Floki.find(html, "[aria-label='Daily recorded tokens'] [tabindex='0']")) == period
      assert length(Floki.find(html, "[aria-label='Daily finished attempts'] [tabindex='0']")) == period
      assert Floki.find(html, ".factory-utc-bars.dense") != [] == (period == 14)
      assert Floki.attribute(html, "[aria-labelledby=factory-daily-breakdown]", "tabindex") == ["0"]
      assert table_row(html, "2026-11-15") == ["No data collected", "—", "—", "—", "—", "—"]
      assert table_row(html, "2026-11-16") == ["Complete", "0", "0", "0", "0", "0"]
      assert table_row(html, "2026-11-17") == ["Partial", "80", "20", "4", "1", "1"]
      assert table_row(html, "2026-11-18") == ["Partial", "—", "—", "0", "0", "0"]
      assert text(html, "[aria-label='Analytics metrics']") =~ "66.7%"
      assert text(html, "[aria-label='Analytics metrics']") =~ "30.5 s"
      assert text(html, ".pace-number") =~ "2.0"
      assert text(html, ".pace-card p") == "6 finished runs across 3 observed UTC dates"
      assert text(html, ".chart-body .meta") =~ "catch-up totals received that day"
      assert text(html, ".factory-coverage") =~ "Observed through"
      assert text(html, ".factory-coverage") =~ "Collection began"
      assert text(html, ".factory-undated") =~ "Last activity"
      assert text(html, ".factory-undated") =~ "Recovered"
      assert text(html, ".panel-head h2") =~ "Finish time unknown"
      assert Floki.attribute(html, ".outcome-bar", "aria-hidden") == ["true"]

      assert Enum.any?(Floki.attribute(html, ".plot-cell", "aria-label"), fn label ->
               label == "2026-11-17 · Partial · Input 80 · Output 20"
             end)
    end
  end

  test "analytics distinguishes loading, raw counters, failed checkpoints, empty history and sub-second precision" do
    assert text(analytics(nil), "[role=status]") == "Loading project analytics…"
    payload = %{codex_totals: %{input_tokens: 0, output_tokens: 19}}

    for {code, explanation} <- [
          {:unbound_project, "Daily collection requires a bound project profile."},
          {:collector_unavailable, "The metrics collector is unavailable."}
        ] do
      raw = analytics(%{health: :unavailable, code: code}, 7, payload)
      assert text(raw, "[aria-label='Live runtime counters']") =~ explanation
      assert text(raw, ".metric-value") == "019"
      assert Floki.find(raw, "table") == []
    end

    empty_window = ProjectMetrics.window(7, :missing_test_collector)
    empty = %{empty_window | health: :degraded, code: :write_failed}
    html = analytics(empty)
    assert text(html, "[role=status]") =~ "Showing the last saved coverage"
    assert text(html, ".factory-coverage") == "No data collected in this window."
    assert text(html, ".pace-card p") == "No data collected for this period."
    assert text(html, ".metric-value") == "————"
    assert Floki.find(html, ".outcome-bar") == []

    precise = put_in(empty, [:totals, :median_duration_seconds], 0.048)
    assert text(analytics(precise), ".metric-value") =~ "<0.1 s"
  end

  test "settings exposes named tabs with one keyboard entry and the active panel's effective values" do
    general = settings(%{project: %{"id" => "lab"}})
    assert Floki.attribute(general, "[role=tablist]", "phx-hook") == ["FactoryTabs"]
    assert Floki.attribute(general, "[role=tab][aria-selected=true]", "id") == ["settings-tab-general"]
    assert Floki.attribute(general, "[role=tab][tabindex='0']", "id") == ["settings-tab-general"]
    assert Floki.attribute(general, "[role=tab][tabindex='-1']", "id") == ["settings-tab-telegram", "settings-tab-runtime"]
    assert Floki.attribute(general, "#settings-tab-general", "aria-controls") == ["settings-panel-general"]
    assert Floki.attribute(general, "#settings-panel-general", "aria-labelledby") == ["settings-tab-general"]
    assert text(general, "[role=tabpanel]:not([hidden])") =~ "Local operator controls"
    assert text(general, "[role=tabpanel]:not([hidden])") =~ "lab-fixture"
    assert Floki.find(general, "#factory-browser-alerts[data-enable-factory-alerts]") != []

    legacy = settings(%{writable: false, settings: %{tracker: %{kind: "memory", project_slug: nil}}})
    assert text(legacy, "#settings-panel-general") =~ "Standalone workflow"
    assert text(legacy, "#settings-panel-general") =~ "Read-only"
    refute text(legacy, "#settings-panel-general") =~ "Tracker project"
    assert Floki.find(legacy, "#factory-browser-alerts") == []

    runtime = settings(%{tab: "runtime", intake: "Paused", runtime_port: 4_000})
    assert Floki.attribute(runtime, "[role=tab][tabindex='0']", "href") == ["/factory/settings?tab=runtime"]
    assert Floki.attribute(runtime, "[role=tabpanel]:not([hidden])", "id") == ["settings-panel-runtime"]
    assert text(runtime, "#settings-panel-runtime") =~ "Paused"
    assert text(runtime, "#settings-panel-runtime") =~ "30000 ms"
    assert text(runtime, "#settings-panel-runtime") =~ "4000"

    unavailable = settings(%{tab: "runtime"})
    assert text(unavailable, "#settings-panel-runtime") =~ "Unavailable"
    refute text(unavailable, "#settings-panel-runtime") =~ "Dashboard port"
  end

  test "settings masks a fresh bot token and separates pairing, test response and read-only states" do
    assert text(settings(%{tab: "telegram"}), ".settings-readout") =~ "Telegram is unavailable in this runtime."
    secret_fixture = "saved-token-never-rendered"
    status = %{status: "not connected", error: "Verification unavailable", pairing_url: nil, token: secret_fixture}
    setup = settings(%{tab: "telegram", telegram: status, token_error: "Check the requested bot token"})
    assert text(setup, "[role=alert]") == "Verification unavailable"
    assert text(setup, "#factory-telegram-token-error") == "Check the requested bot token"
    assert Floki.attribute(setup, "#factory-telegram-token", "type") == ["password"]
    assert Floki.attribute(setup, "#factory-telegram-token", "autocomplete") == ["off"]
    assert Floki.attribute(setup, "#factory-telegram-token", "value") == []
    refute Floki.raw_html(setup) =~ secret_fixture

    url = "https://t.me/fixture_lab_bot?start=private-pairing"
    pairing = %{status | status: "waiting for private pairing", error: nil, pairing_url: url}
    pending = settings(%{tab: "telegram", telegram: pairing, notice: "Pairing link renewed"})
    assert Floki.attribute(pending, "[target=_blank]", "href") == [url]
    assert Floki.attribute(pending, "[target=_blank]", "rel") == ["noopener noreferrer"]
    assert text(pending, "[phx-click=telegram_renew]") == "Generate a new pairing link"
    assert text(pending, "[role=status]") =~ "Pairing link renewed"
    assert Floki.find(pending, "[phx-click=telegram_test]") == []

    for {test_outcome, label} <- [
          {"option_1", "Test answer · Option 1"},
          {"option_2", "Test answer · Option 2"},
          {"queued_for_reply", "Test question · Queued for reply"},
          {nil, "Test question"}
        ] do
      paired = Map.merge(pairing, %{status: "connected", last_test: %{status: test_outcome, at: @at}})
      html = settings(%{tab: "telegram", telegram: paired, test_notice: "Test question sent"})
      assert text(html, "[role=status] strong") == label
      assert text(html, "[role=status]") =~ "Test question sent"
      assert Floki.attribute(html, "[role=status] time", "datetime") == [@at]
      assert text(html, "[phx-click=telegram_test]") == "Send test question"
      assert Floki.attribute(html, "[phx-click=telegram_renew]", "data-confirm") != []
    end

    readonly = settings(%{tab: "telegram", telegram: %{pairing | status: "connected"}, writable: false})
    assert text(readonly, ".settings-readout") =~ "paired private chat"
    assert Floki.find(readonly, "#factory-telegram-setup, [phx-click=telegram_renew], [phx-click=telegram_test], [target=_blank]") == []
  end

  test "board selects the exact milestone and issue while retaining Linear Done counts and custom lanes" do
    milestone = %{id: "launch", name: "Spring launch", target_date: "2026-12-01", sort_order: 1}

    items = [
      issue(%{id: "LAB-1", priority: 1, title: "API latency", attention: true, milestone: milestone}),
      issue(%{id: "LAB-2", priority: 2, title: "UI layout", state: "Done", state_type: "completed", milestone: milestone}),
      issue(%{id: "LAB-3", priority: 3, title: "Internal notes", state: "In Progress"}),
      issue(%{id: "LAB-4", priority: 4, title: "Review risks", state: "On Hold"}),
      issue(%{id: "LAB-5", priority: 0, title: "Design handoff", state: "Todo"})
    ]

    holds = %{"LAB-4" => %{"reason" => "awaiting_review"}}
    running = [%{issue_id: "LAB-3"}]
    board = board(%{issues: items, error: "Refresh failed", refreshing: true})
    all = render_board(board, %{mode: "board", holds: holds, running: running})
    assert text(all, ".board-tools") =~ "1 of 5 issues done"
    assert text(all, ".factory-board-stale") == "Project board stale · Showing the last successful update"
    assert text(all, ".milestone[phx-value-milestone=launch]") =~ "Target 2026-12-01"
    assert Floki.find(all, "[phx-click=refresh_board][disabled]") != []
    assert Floki.find(all, "[phx-value-mode=board][aria-pressed=true]") != []
    assert text(all, "[aria-label='In Review'] .lane-empty") == "No issues"
    assert text(all, "[aria-label='On Hold'] #board-card-LAB-4") =~ "Held"
    assert text(all, "#board-card-LAB-3") =~ "Active session"
    assert Enum.map(Floki.find(all, ".board-card .issue-priority"), &Floki.text/1) == ["Urgent", "No priority", "Normal", "High", "Low"]

    attention = render_board(board, %{mode: "attention", holds: holds})
    assert Floki.attribute(attention, ".board-row-title", "phx-value-issue") == ["LAB-1", "LAB-4"]
    assert Floki.attribute(attention, ".board-row-title", "aria-haspopup") == ["dialog", "dialog"]

    selected = render_board(board, %{mode: "all", search: "ui lAYout", milestone: "launch"})
    assert Floki.attribute(selected, ".board-row-title", "phx-value-issue") == ["LAB-2"]
    assert Floki.find(selected, ".milestone[phx-value-milestone=launch][aria-pressed=true]") != []

    unassigned = render_board(board, %{mode: "all", milestone: "unassigned"})
    assert Floki.attribute(unassigned, ".board-row-title", "phx-value-issue") == ["LAB-3", "LAB-4", "LAB-5"]
    assert Floki.attribute(unassigned, "[aria-label='Project issues']", "tabindex") == ["0"]
  end

  test "board reports loading, lost freshness and the empty reason for each selected mode" do
    assert text(render_board(nil), ".panel-empty") == "Loading issues…"
    assert text(render_board(board(%{updated_at: nil})), ".panel-empty") == "Loading issues…"
    unavailable = render_board(board(%{updated_at: nil, error: "Fixture refresh unavailable"}))
    assert text(unavailable, ".panel-empty") == "Project issues unavailable."
    assert text(unavailable, ".factory-board-stale") == "Fixture refresh unavailable"
    assert text(render_board(board(), %{mode: "attention"}), ".panel-empty") == "No issues need attention in this scope."
    assert text(render_board(board(), %{mode: "all", search: "absent"}), ".panel-empty") == "No issues match your search."
    assert text(render_board(board(), %{mode: "board"}), ".panel-empty") == "No issues in this milestone."
  end

  test "drawer keeps dependencies, saved evidence, verification source and the exact stop confirmation" do
    item =
      issue(%{
        priority: 3,
        artifacts: ["plan.md"],
        dependencies_incomplete: true,
        dependencies: [
          %{identifier: "LAB-6", url: "https://linear.app/fixture/issue/LAB-6", state: "Done"},
          %{identifier: "LAB-7", url: nil, state: nil}
        ],
        verification: receipt("stale"),
        host_receipt_required: true
      })

    live_run = %{attempt_id: "attempt-exact", session_id: "session-exact", last_message: "Validated source checkout"}
    prompt = drawer(item, %{run: live_run})
    assert Floki.attribute(prompt, "[phx-click=ask_stop]", "phx-value-attempt") == ["attempt-exact"]

    open = drawer(item, %{run: live_run, confirm_stop: live_run.attempt_id, action_notices: %{stop: "Stop pending"}})
    assert Floki.attribute(open, "dialog", "aria-labelledby") == ["factory-issue-LAB-1-title"]
    assert text(open, ".issue-confirm") =~ "attempt-exact"
    assert Floki.attribute(open, "[phx-click=stop]", "phx-value-attempt") == ["attempt-exact"]
    assert text(open, ".issue-result") == "Stop pending"
    assert text(open, ".issue-run-event") == "Validated source checkout"
    assert text(open, "#factory-dependencies-LAB-1") =~ "Status unavailable"
    assert text(open, "#factory-dependencies-LAB-1") =~ "incomplete dependency list"
    assert text(open, "#factory-verification-LAB-1") =~ "Source changed since the verified check."
    assert text(open, "#factory-verification-LAB-1") =~ item.verification["source_sha256"]
    assert Floki.attribute(open, "#factory-verification-LAB-1 time", "datetime") == [@at]
    assert Floki.attribute(open, "#factory-verification-LAB-1 pre", "tabindex") == ["0"]
    assert Floki.attribute(open, "[phx-click=inspect_artifact]", "phx-value-name") == ["plan.md"]

    changed = drawer(item, %{run: live_run, confirm_stop: "retired-attempt"})
    assert Floki.find(changed, "[phx-click=stop]") == []

    hold = %{"reason" => "awaiting_review", "held_at" => @at}

    history = %{
      runs: [%{id: "saved-run", started_at: @at, status: "interrupted"}],
      run_id: "saved-run",
      kind: "message",
      truncated: true,
      more: true,
      events: [%{id: 1, at: @at, kind: "message", title: "Agent update", text: "Stored runtime checkpoint"}]
    }

    previous_request = %{
      dom_id: "older-request",
      tone: "resolved",
      icon: "check-circle",
      label: "Reply received",
      question: "Which source revision was approved?",
      action: "View request"
    }

    held =
      drawer(item, %{
        hold: hold,
        project_profile: true,
        history: history,
        inspection: %{kind: :artifact, name: "plan.md", content: "Approved plan"},
        prior_requests: [previous_request],
        action_notices: %{
          recover: "Next run queued",
          instruction: "Instruction saved",
          artifact: "Artifact loaded",
          verify: "Host check started"
        }
      })

    assert text(held, ".issue-run") =~ "The prior run is held for review."
    blocked = drawer(item, %{hold: Map.put(hold, "detail", "Required tests failed.")})
    assert text(blocked, ".issue-run") =~ "Required tests failed."

    for {reason, label} <- [{"delivered", "Completed"}, {"native_delivery", "Finishing delivery"}] do
      receipt = %{"reason" => reason, "detail" => "Current publication checkpoint"}
      shown = drawer(item, %{payload: %{operator: %{deliveries: %{item.id => receipt}}}})
      assert text(shown, ".issue-run") =~ label
      assert text(shown, ".issue-run") =~ "Current publication checkpoint"
      refute text(shown, ".issue-run") =~ "Held"
    end

    assert text(held, "#factory-history-LAB-1") =~ "Older events were removed by retention."
    assert Floki.attribute(held, "#factory-history-run-form-LAB-1 option[selected]", "value") == ["saved-run"]
    assert Floki.attribute(held, "#factory-history-kind-form-LAB-1 option[selected]", "value") == ["message"]
    assert text(held, ".issue-timeline") =~ "Stored runtime checkpoint"
    assert text(held, "[phx-click=history_older]") == "Load older events"
    assert text(held, "#factory-artifacts-LAB-1 pre") == "Approved plan"
    assert text(held, "#factory-artifacts-LAB-1 [role=status]") == "Artifact loaded"
    assert text(held, "#factory-instructions-LAB-1 [role=status]") == "Instruction saved"
    assert text(held, "#factory-verification-LAB-1 [role=status]") == "Host check started"
    assert text(held, "#factory-recovery-result-LAB-1[role=status]") == "Next run queued"
    assert text(held, "#factory-owner-history-LAB-1") =~ "Reply received"
    assert Floki.attribute(held, "[name=hold_id]", "value") == [@at]

    readonly = drawer(item, %{hold: %{"reason" => "Stopped by operator"}, writable: false, inspection: %{kind: :changes, content: "Saved diff"}})
    assert text(readonly, ".issue-run") =~ "The scheduler holds this issue."
    assert text(readonly, "#factory-changes-LAB-1 pre") == "Saved diff"
    assert text(readonly, ".issue-sheet") =~ "Read-only"
    assert Floki.find(readonly, "[phx-click=verify], [phx-submit=save_instruction], [phx-submit=issue_recovery]") == []
  end

  test "host and legacy recovery buttons explain blocked cases and preserve verified receipt output" do
    with_verification_profile(%{"verification" => ["git", "status"]})
    item = issue(%{verification: receipt("passed"), host_receipt_required: true})

    for {attrs, changes, host_reason, recovery_reason} <- [
          {%{}, %{}, "", ""},
          {%{payload: operator(false)}, %{}, "Pause intake first.", "Pause intake first."},
          {%{payload: operator(true, [%{issue_id: "OTHER-1"}])}, %{}, "Wait for active runs to finish.", "Wait for active runs to finish."},
          {%{board: %{verifying: true, verifying_issue: @issue}}, %{}, "Host verification is running.", "Wait for the host verification to finish."},
          {%{board: %{error: "Could not refresh"}}, %{}, "Refresh the project board first.", "Refresh the project board first."},
          {%{}, %{workspace: nil}, "The issue needs a verified local workspace.", "The issue needs a verified local workspace."},
          {%{}, %{comments_incomplete: true}, "", "Refresh the incomplete Workpad first."},
          {%{}, %{workpad: nil}, "", "A saved Workpad is required."},
          {%{}, %{verification: receipt("failed")}, "", "A current passed host verification is required."}
        ] do
      html = drawer(Map.merge(item, changes), attrs)
      assert text(html, "#factory-host-guard") == host_reason
      assert text(html, "#factory-recovery-guard") == recovery_reason
      assert Floki.find(html, "[phx-click=verify][disabled]") != [] == (host_reason != "")
      assert Floki.find(html, "[phx-submit=issue_recovery] button[disabled]") != [] == (recovery_reason != "")
    end

    for {status, label} <- [{"passed", "Passed"}, {"failed", "Failed"}, {"interrupted", "Interrupted"}, {"stale", "Stale"}] do
      html = drawer(%{item | verification: receipt(status)})
      assert text(html, ".issue-checkpoint .status") == label
      assert text(html, "#factory-verification-LAB-1 pre") == "Verification fixture output"
    end

    busy = drawer(item, %{board: %{verifying: true, verifying_issue: @issue}})
    assert text(busy, ".issue-checkpoint .status") == "Running"

    for {code, error} <- [
          {:stale_target, "The issue changed while the host check was starting."},
          {:verification_receipt_write_failed, "The host could not save the verification receipt."},
          {:workspace_changed, "The host check was interrupted or could not finish."}
        ] do
      html = drawer(item, %{board: %{verification_error: @issue, verification_code: code}})
      assert text(html, "#factory-verification-LAB-1 [role=status]") == error
    end
  end

  test "absent fixed verification command preserves evidence and explains the disabled action" do
    with_verification_profile(%{"verification" => []})
    html = drawer(issue(), %{project_profile: true})
    assert text(html, "#factory-host-guard") == "This profile has no fixed host verification command."
    assert Floki.find(html, "[phx-click=verify][disabled]") != []
    assert text(html, ".issue-checkpoint .status") == "Unavailable"
    assert text(html, "#factory-verification-LAB-1") =~ "No host verification receipt"
  end

  defp start_analytics_fixture do
    {:ok, root} = PathSafety.canonicalize(Path.join(System.tmp_dir!(), "analytics-ui-#{System.unique_integer([:positive])}"))
    on_exit(fn -> File.rm_rf!(root) end)
    clock = start_supervised!({Agent, fn -> ~U[2026-11-16 00:00:00Z] end})
    path = Path.join(root, "project-metrics.json")
    server = start_supervised!({ProjectMetrics, name: nil, project_id: "lab", path: path, clock: fn -> Agent.get(clock, & &1) end, pulse_ms: nil})
    %{server: server, clock: clock}
  end

  defp recover_without_finish(server, clock) do
    at = ~U[2026-11-17 23:58:00Z]
    set_time(clock, at)

    {worker, ref} =
      spawn_monitor(fn ->
        receive do
          :exit -> :ok
        end
      end)

    binding = %{id: "unsettled", project_id: "lab", issue_id: "LAB-8", worker_pid: worker}
    assert :ok = ProjectMetrics.start_attempt(binding, at, server)
    send(worker, :exit)
    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}
    {:ok, recovered, 0} = DateTime.from_iso8601(@recovered)
    set_time(clock, recovered)
    assert :ok = ProjectMetrics.checkpoint(server)
  end

  defp set_time(clock, at), do: Agent.update(clock, fn _ -> at end)

  defp analytics(metrics, period \\ 7, payload \\ nil) do
    assigns = %{metrics: metrics, period: period, payload: payload}
    render_component(&FactoryAnalytics.analytics/1, assigns) |> Floki.parse_fragment!()
  end

  defp table_row(html, date) do
    html
    |> Floki.find("table tbody tr")
    |> Enum.find(&(Floki.attribute(&1, "time", "datetime") == [date]))
    |> Floki.find("td")
    |> Enum.map(&Floki.text/1)
  end

  defp settings(overrides) do
    assigns = %{
      base: "/factory",
      tab: "general",
      project: %{},
      project_name: "Lab",
      settings: %{
        tracker: %{kind: "linear", project_slug: "lab-fixture"},
        agent: %{max_concurrent_agents: 3},
        polling: %{interval_ms: 30_000}
      },
      telegram: nil,
      notice: nil,
      token_error: nil,
      test_notice: nil,
      attention: [],
      writable: true,
      runtime_port: nil,
      intake: nil
    }

    render_component(&FactorySettings.settings/1, Map.merge(assigns, overrides)) |> Floki.parse_fragment!()
  end

  defp render_board(board, overrides \\ %{}) do
    assigns = Map.merge(%{board: board, mode: "all", milestone: "", search: "", holds: %{}, running: []}, overrides)
    model = FactoryBoard.present(board, assigns.holds, assigns.mode, assigns.milestone, assigns.search)
    render_component(&FactoryBoard.board/1, Map.put(assigns, :model, model)) |> Floki.parse_fragment!()
  end

  defp board(overrides \\ %{}), do: Map.merge(%{issues: [], updated_at: @at, refreshing: false, error: nil}, overrides)

  defp issue(overrides \\ %{}) do
    data = %{
      id: @issue,
      identifier: @issue,
      title: "Verify delivery evidence",
      state: "Backlog",
      state_type: "backlog",
      workspace: "/fixture/worktree",
      url: "https://linear.app/fixture/issue/LAB-1",
      priority: 0,
      milestone: nil,
      dependencies: [],
      dependencies_incomplete: false,
      revision: @at,
      workpad: "Saved Workpad content",
      workpad_updated_at: @at,
      stage: "Review",
      attention: false,
      comments_incomplete: false,
      blocker: nil,
      host_receipt_required: false,
      next_action: "Check the smoke test",
      artifacts: [],
      verification: nil
    }

    data = Map.merge(data, overrides)
    %{data | identifier: data.id}
  end

  defp drawer(item, overrides \\ %{}) do
    history = %{error: nil, runs: [], run_id: nil, kind: "all", events: [], more: false, truncated: false}

    assigns = %{
      item: item,
      run: nil,
      hold: nil,
      board: board(),
      payload: operator(true),
      inspection: nil,
      confirm_stop: nil,
      writable: true,
      project_profile: false,
      request: nil,
      base: "/factory",
      action_notices: %{},
      prior_requests: []
    }

    assigns = Map.put(Map.merge(assigns, overrides), :board, board(overrides[:board] || %{}))
    assigns = Map.put(assigns, :history, Map.merge(history, overrides[:history] || %{}))
    render_component(&FactoryBoard.drawer/1, assigns) |> Floki.parse_fragment!()
  end

  defp operator(paused, running \\ []), do: %{running: running, operator: %{paused: paused, instructions: %{}}}

  defp receipt(status) do
    %{"status" => status, "finished_at" => @at, "output" => "Verification fixture output", "source_sha256" => String.duplicate("a", 64)}
  end

  defp with_verification_profile(profile) do
    original = :sys.get_state(WorkflowStore)
    on_exit(fn -> :sys.replace_state(WorkflowStore, fn _ -> original end) end)
    :sys.replace_state(WorkflowStore, fn state -> %{state | settings: %{state.settings | project: profile}} end)
  end

  defp text(html, selector), do: html |> Floki.find(selector) |> Floki.text() |> String.trim()
end
