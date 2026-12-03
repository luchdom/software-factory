defmodule SymphonyElixirWeb.FactoryLiveTest do
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias SymphonyElixir.GitHub.Client, as: GitHubClient
  alias SymphonyElixir.{OperatorBoard, OperatorOperations, OperatorScope, OperatorTelegram, PathSafety, RunHistory}
  alias SymphonyElixirWeb.{Endpoint, FactoryComponents, FactoryLive, FactoryRequests, StaticAssets}

  @endpoint Endpoint
  @at ~U[2026-11-18 20:30:00Z]

  defmodule Runtime do
    use GenServer

    def start_link(state), do: GenServer.start_link(__MODULE__, state, name: __MODULE__)
    def init(state), do: {:ok, state}
    def handle_call(:snapshot, _from, state), do: {:reply, state.snapshot, state}

    def handle_call({:operator_control, :request_list, %{"expected_scope" => expected}}, _from, state) do
      {:reply, {:ok, %{requests: state.requests, scope_id: Map.get(state, :request_scope, expected)}}, state}
    end

    def handle_call({:operator_control, :decision_operation_list, _}, _from, state), do: {:reply, {:ok, []}, state}

    def handle_call({:board_move_to_todo, scope, item}, _from, state) do
      send(state.test, {:board_move, scope, item})
      {:reply, Map.get(state, :board_move, :ok), state}
    end

    def handle_call({:operator_control, :pause, params}, _from, state) do
      send(state.test, {:control, :pause, params})
      {:reply, {:ok, %{}}, put_in(state.snapshot.operator.paused, true)}
    end

    def handle_call({:operator_control, :continue_intake, params}, _from, state) do
      send(state.test, {:control, :continue_intake, params})
      {:reply, {:ok, %{}}, put_in(state.snapshot.operator.paused, false)}
    end

    def handle_call({:operator_control, :stop, %{"id" => issue_id, "attempt_id" => attempt} = params}, _from, state) do
      send(state.test, {:control, :stop, params})

      case Enum.split_with(state.snapshot.running, &(&1.attempt_id == attempt && &1.issue_id == issue_id)) do
        {[_], running} ->
          operator = %{state.snapshot.operator | paused: true, holds: %{issue_id => %{"reason" => "review"}}}
          snapshot = %{state.snapshot | running: running, operator: operator}
          {:reply, {:ok, %{}}, %{state | snapshot: snapshot}}

        _ ->
          {:reply, {:error, :stale_run}, state}
      end
    end

    def handle_call({:operator_control, :instruction, params}, _from, state) do
      send(state.test, {:control, :instruction, params})
      {:reply, {:ok, %{}}, put_in(state.snapshot.operator.instructions[params["id"]], params["text"])}
    end

    def handle_call({:operator_control, :request_reply, params}, _from, state) do
      send(state.test, {:control, :request_reply, params})
      id = params["address"]["issue_id"]
      current = state.requests[id]
      receipt = %{id: "saved-test", answer: params["answer"], source: "browser", recorded_at: "2026-11-18T20:30:00Z"}

      view = %{
        current
        | status: :answer_saved,
          receipt: receipt,
          answer_allowed: false,
          queue_allowed: current.delivery == :held
      }

      {:reply, {:ok, view}, put_in(state.requests[id], view)}
    end

    def handle_call({:operator_control, :request_queue, %{"address" => %{"issue_id" => id}} = params}, _from, state) do
      send(state.test, {:control, :request_queue, params})
      request = state.requests[id]

      if params["hold_id"] == request.hold_id && request.status == :answer_saved do
        queued = %{request | status: :queued, queue_allowed: false}
        {:reply, {:ok, queued}, put_in(state.requests[id], queued)}
      else
        {:reply, {:error, :stale_request}, state}
      end
    end
  end

  defmodule BoardActions do
    use GenServer

    def start_link(state), do: GenServer.start_link(__MODULE__, state, name: OperatorBoard)
    def init(state), do: {:ok, state}

    def handle_cast(:refresh, state) do
      send(state.test, :board_refreshed)
      {:noreply, state}
    end

    def handle_call(:snapshot, _from, state), do: {:reply, state.board, state}

    def handle_call({:verify, id, revision, :browser, _scope}, _from, state) do
      send(state.test, {:board_action, :verify, id, revision})
      {:reply, state.verify, state}
    end

    def handle_call({:resume_target, id, revision, note, {:interactive, _scope}}, _from, state) do
      send(state.test, {:board_action, :return, id, revision, note})
      {:reply, state.resume, state}
    end

    def handle_call({:requeue_review, %{id: id, revision: revision}, hold, note, _query}, _from, state) do
      send(state.test, {:board_action, :requeue, id, revision, hold, note})
      {:reply, state.requeue, state}
    end
  end

  setup do
    old = Application.get_env(:symphony_elixir, Endpoint)
    on_exit(fn -> Application.put_env(:symphony_elixir, Endpoint, old) end)
    root = Path.join(System.tmp_dir!(), "factory-live-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {:ok, root} = PathSafety.canonicalize(root)
    on_exit(fn -> File.rm_rf!(root) end)

    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory", workspace_root: root)
    %{root: root}
  end

  test "serves factory-specific versioned assets and gated catalogue beside the legacy dashboard", %{root: root} do
    runtime = start_runtime()
    start_endpoint(runtime, root)

    response = html_response(get(build_conn(), "/factory"), 200)
    assert response =~ "Real-time workflow view"
    assert response =~ "Loading runtime snapshot"
    assert response =~ StaticAssets.factory_css_url()
    assert response =~ StaticAssets.factory_js_url()
    refute response =~ "/dashboard.css"

    css = build_conn() |> get(StaticAssets.factory_css_url()) |> response(200)
    assert css =~ "--canvas: #e8e9ec"
    assert css =~ ".portrait {"
    assert html_response(get(build_conn(), "/legacy"), 200) =~ "Symphony Observability"

    {:ok, catalogue, _html} = live(build_conn(), "/factory/design-system")
    assert has_element?(catalogue, "#catalogue-buttons .button-dashboard.button-primary", "Add project")
    assert has_element?(catalogue, "#catalogue-buttons .button-dashboard:not(.button-primary)", "Open dashboard")
    assert has_element?(catalogue, "#catalogue-buttons .button-form.button-primary:not([disabled])", "Save name")
    assert has_element?(catalogue, "#catalogue-buttons .button-form.button-primary[disabled][aria-busy='true']", "Saving name…")
    assert has_element?(catalogue, "#catalogue-buttons .button-form:not(.button-primary)", "Cancel")
    assert has_element?(catalogue, "#catalogue-buttons .intake-button[data-state='paused']", "Resume intake")
    assert has_element?(catalogue, "#catalogue-buttons .intake-button[data-state='open'][disabled][aria-busy='true']", "Pausing…")
    assert has_element?(catalogue, "#catalogue-buttons .intake-button[data-state='paused'][disabled][aria-busy='true']", "Resuming…")
    assert has_element?(catalogue, "#catalogue-managed-settings #factory-managed-settings[data-tab='projects']")
    render_change(catalogue, "example", %{"example" => "empty"})
    assert has_element?(catalogue, "#factory-workflow-settings .button-form.button-primary", "Save workflow settings")
    assert has_element?(catalogue, "#factory-workflow-settings-link[href='#catalogue-workflow-settings']", "Open Workflow settings")
    catalogue |> form("#factory-workflow-settings", %{"linear_project" => "INVALID slug"}) |> render_submit()
    assert has_element?(catalogue, "#factory-workflow-settings [role=alert]", "Enter a valid Linear project slug ID.")
    catalogue |> form("#factory-workflow-settings", %{"linear_project" => "new-fixture-123"}) |> render_submit()
    assert has_element?(catalogue, "#factory-workflow-settings [role=status]", "Example settings saved.")
    refute has_element?(catalogue, "#factory-workflow-settings-link")
    render_change(catalogue, "example", %{"example" => "populated"})
    catalogue |> element("#external-stop-trigger") |> render_click()
    catalogue |> element("#external-stop-cancel") |> render_click()
    refute has_element?(catalogue, "#external-stop-confirmation")
    catalogue |> element("#external-stop-trigger") |> render_click()
    catalogue |> element("[phx-value-action='stop']", "Confirm stop") |> render_click()
    assert has_element?(catalogue, "button", "Resume held run")
    catalogue |> element("[phx-value-action='resume-run']") |> render_click()
    assert has_element?(catalogue, "#external-stop-trigger", "Stop current run")
    assert has_element?(catalogue, "#stage-audit", "Current")
    assert has_element?(catalogue, "#factory-stage-problem", "Acceptance · Failed")
    assert has_element?(catalogue, "#factory-stage-problem", "never reached the warehouse queue")
    catalogue |> element("#stage-acceptance button") |> render_click()
    assert has_element?(catalogue, "#catalogue-session-inspector .factory-stage-explanation", "Fix the routing fallback")
    assert has_element?(catalogue, "#stage-history-acceptance", "No reason was recorded for this occurrence.")
    catalogue |> element("#stage-build button") |> render_click()
    assert has_element?(catalogue, "#catalogue-session-inspector .status-waiting", "Blocked")
    assert has_element?(catalogue, "#catalogue-session-inspector .factory-stage-explanation", "The printer model is still unconfirmed.")
    catalogue |> element(".session-agents button", "Coordinator") |> render_click()
    assert has_element?(catalogue, "#catalogue-session-inspector .inspector-id", "Coordinator")
    catalogue |> form("form[phx-change=example]", %{"example" => "loading"}) |> render_change()
    assert has_element?(catalogue, ".graph-empty", "Loading")
    assert has_element?(catalogue, "#catalogue-session-inspector", "Loading session…")
    render_change(catalogue, "example", %{"example" => "empty"})
    assert has_element?(catalogue, ".graph-empty", "No active sessions")
    assert has_element?(catalogue, ".inline-inspector", "No session selected.")
    refute has_element?(catalogue, "#catalogue-session-inspector .inspector-id", "Coordinator")
    render_change(catalogue, "example", %{"example" => "stale"})
    assert has_element?(catalogue, ".notice", "Snapshot stale")
    catalogue |> element("#stage-audit button") |> render_click()
    catalogue |> element("button.roster-agent[phx-value-id='pm-a']") |> render_click()
    catalogue |> element("button.request-action", "Review decision") |> render_click()
    assert has_element?(catalogue, "dialog .recommended", "Recommended")
    catalogue |> form(".factory-request-answer", %{"answer" => "1"}) |> render_submit()
    assert has_element?(catalogue, "dialog .decision-saved", "Keep the current release scope")
    catalogue |> element("[data-dialog-close]") |> render_click()
    catalogue |> element("button", "Answer question") |> render_click()
    assert has_element?(catalogue, "dialog textarea")
    assert render_submit(catalogue, "save_answer", %{"answer" => " "}) =~ "Enter an answer"
    catalogue |> form(".factory-request-answer", %{"answer" => "Patio"}) |> render_change()
    assert has_element?(catalogue, ".factory-request-answer button:not([disabled])", "Save answer")
    catalogue |> form(".factory-request-answer", %{"answer" => "Patio"}) |> render_submit()
    assert has_element?(catalogue, "dialog .decision-saved", "Patio")
    catalogue |> element("[data-dialog-close]") |> render_click()
    catalogue |> element(".board-row-title", "DEMO-104") |> render_click()
    assert has_element?(catalogue, "dialog .issue-checkpoint", "Saved checkpoint")
    catalogue |> element("[data-dialog-close]") |> render_click()
    render_change(catalogue, "example", %{"example" => "populated"})
    catalogue |> element("[phx-click=move_board_issue]") |> render_click()
    assert has_element?(catalogue, ".board-lane[aria-label=Todo] #board-card-demo-ready")
    catalogue |> element("[phx-click=open_board_request]") |> render_click()
    assert has_element?(catalogue, "dialog .recommended", "Recommended")
    catalogue |> element("[data-dialog-close]") |> render_click()
    assert has_element?(catalogue, ".agent-card-defined", "No activity reported")
    catalogue |> form("#factory-agent-search", %{"search" => "Product manager"}) |> render_change()
    catalogue |> element(".agent-card-defined", "Product manager") |> render_click()
    assert has_element?(catalogue, "#factory-inspector", "Publish the product decision")
    catalogue |> element("#factory-inspector button", "Activity log") |> render_click()
    assert has_element?(catalogue, "#factory-inspector .trace-body", "No retained activity")
    catalogue |> element("#factory-inspector button", "Follow session") |> render_click()
    catalogue |> form("#catalogue-period-form", %{"period" => "14"}) |> render_change()
    assert has_element?(catalogue, ".pace-number", "1.5")
    assert has_element?(catalogue, "td", "No data collected")
    assert has_element?(catalogue, "h2", "Finish time unknown")

    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "linear", workspace_root: root)
    assert build_conn() |> get("/factory/design-system") |> response(404) == "Not Found"
  end

  test "a retained stage failure explains its own occurrence and opens the matching saved work", %{root: root} do
    item = issue("UI-1", "Warehouse routing")
    start_board_actions(item)
    runtime = start_runtime()
    history = start_endpoint(runtime, root)
    {:ok, run} = RunHistory.start_run(item, [], history)

    base = report()
    time = DateTime.to_iso8601(@at)
    previous = %{id: "accepted-history-1", stage_id: "acceptance", entered_at: time, finished_at: time, outcome: "failed"}

    current =
      Map.merge(previous, %{
        id: "accepted-history-2",
        reason: "The fixture browser did not render the station selection.",
        next_action: "Fix the station selector and rerun acceptance."
      })

    acceptance = %{id: "acceptance", label: "Acceptance", team: ["qa"]}

    reported = %{
      base
      | stages: base.stages ++ [acceptance],
        occurrences: [previous, current],
        current_occurrence_id: nil,
        waits: []
    }

    assert :ok = RunHistory.record_workflow(run, reported, nil, history)
    assert :ok = RunHistory.finish(run, :failed, history)

    {:ok, view, _html} = live(build_conn(), "/?session=#{run}&session_issue=UI-1&stage=acceptance")
    refresh(view)
    assert has_element?(view, "#factory-stage-problem", "The fixture browser did not render the station selection.")
    assert has_element?(view, "#factory-inspector .factory-stage-explanation", "Fix the station selector and rerun acceptance.")
    assert has_element?(view, "#stage-history-acceptance", "No reason was recorded for this occurrence.")

    evidence = "/board?issue=UI-1&evidence=saved"
    link = "#factory-inspector [data-occurrence=accepted-history-2] a[href='#{evidence}']"

    assert_eventually(fn ->
      refresh(view)
      has_element?(view, link, "Open saved work")
    end)

    view |> element("#factory-stage-problem a", "Open saved work") |> render_click()
    assert_patch(view, evidence)
    assert has_element?(view, "dialog #factory-saved-work[data-dialog-initial-focus='saved-work']", "Workpad")
    assert has_element?(view, "dialog #factory-workpad-UI-1", "Verify the ticket layout.")
    view |> element("dialog [data-dialog-close]") |> render_click()
    assert_patch(view, "/board")

    foreign = %{item | id: "foreign-issue-id"}
    put_snapshot(runtime, %{snapshot() | running: [running(foreign, run, reported)]})
    render_patch(view, "/factory")
    refresh(view)
    assert has_element?(view, "#factory-stage-problem", "Acceptance · Failed")
    refute has_element?(view, "#factory-stage-problem a", "Open saved work")
  end

  test "canonical routes switch renderers without changing the runtime or retained work", %{root: root} do
    runtime = start_runtime()
    history = start_endpoint(runtime, root)
    issue = issue("UI-1", "Warehouse routing")
    {:ok, id} = RunHistory.start_run(issue, [], history)
    assert :ok = RunHistory.finish(id, :completed, history)
    before = %{runtime: :sys.get_state(runtime), history: RunHistory.sessions(issue.identifier, history)}

    assert html_response(get(build_conn(), "/"), 200) =~ "Real-time workflow view"
    assert html_response(get(build_conn(), "/legacy"), 200) =~ "Symphony Observability"
    assert html_response(get(build_conn(), "/factory"), 200) =~ "Real-time workflow view"
    assert html_response(get(build_conn(), "/design-system"), 200) =~ "Fixture data"
    assert html_response(get(build_conn(), "/legacy/design-system"), 200) =~ "Dashboard design system"

    {:ok, view, _html} = live(build_conn(), "/")
    view |> element(".main-nav a", "Board") |> render_click()
    assert_patch(view, "/board")
    view |> element(".main-nav a", "Agents") |> render_click()
    assert_patch(view, "/agents")
    view |> element(".main-nav a", "Analytics") |> render_click()
    assert_patch(view, "/analytics")
    view |> element(".main-nav a", "Event log") |> render_click()
    assert_patch(view, "/events")
    view |> element(".gear-link") |> render_click()
    assert_patch(view, "/settings")
    assert has_element?(view, ".workspace-footer a[href='/legacy']", "Legacy dashboard")

    assert before == %{runtime: :sys.get_state(runtime), history: RunHistory.sessions(issue.identifier, history)}
  end

  test "a configured raw GitHub tracker keeps its live public diagnostics on the legacy dashboard", %{root: root} do
    workflow = Workflow.workflow_file_path()

    File.write!(workflow, """
    ---
    tracker:
      kind: github
      provider:
        repo: "local/fixture"
        api_url: "https://127.0.0.1:1"
        token: "fixture-token"
      active_states: [open]
      terminal_states: [closed]
    workspace:
      root: #{Jason.encode!(root)}
    ---

    Work on {{ issue.identifier }}.
    """)

    assert :ok = WorkflowStore.force_reload()
    assert %{project: nil, tracker: %{kind: "github"}} = Config.settings!()
    assert {:error, :scope_unavailable} = OperatorScope.current()

    raw = %{"number" => 42, "title" => "Fixture GitHub issue", "state" => "open"}
    issue = GitHubClient.normalize_issue_for_test(raw, "local/fixture")
    runtime = start_runtime()
    start_endpoint(runtime, root)
    put_snapshot(runtime, %{snapshot() | running: [running(issue, "github-run")]})

    assert redirected_to(get(build_conn(), "/")) == "/legacy"
    assert redirected_to(get(build_conn(), "/factory")) == "/legacy"
    assert redirected_to(get(build_conn(), "/factory/analytics")) == "/legacy"
    assert get(build_conn(), "/factory/design-system") |> response(404) == "Not Found"

    {:ok, view, _html} = live(build_conn(), "/legacy")
    assert has_element?(view, "#runtime-diagnostics[open] .data-table-running tbody", "GH-42")
    assert has_element?(view, ".metric-card .metric-value", "12")
    refute has_element?(view, ".operator-panel")
    refute has_element?(view, ".status-stack a", "Software Factory")

    totals = %{total_tokens: 37, input_tokens: 9, output_tokens: 28, seconds_running: 42}
    put_snapshot(runtime, %{snapshot() | running: [], codex_totals: totals})
    send(view.pid, :observability_updated)
    assert has_element?(view, ".metric-card .metric-value", "37")
    assert has_element?(view, "#runtime-diagnostics .empty-state", "No active sessions")

    use_raw_scope(root, "unverified/linear")
    assert {:error, :scope_unavailable} = OperatorScope.current()
    assert build_conn() |> get("/factory") |> html_response(200) =~ "Real-time workflow view"
  end

  test "legacy forms from an old raw scope cannot write to a new project with the same issue", %{root: root} do
    use_raw_scope(root, "legacy-a")
    item_a = %{issue("UI-1", "Legacy project A") | attention: true}
    item_b = %{item_a | title: "Legacy project B"}
    start_board_actions(item_a)
    runtime = start_runtime()
    start_endpoint(runtime, root)

    {:ok, old_instruction, _html} = live(build_conn(), "/legacy")
    {:ok, old_resume, _html} = live(build_conn(), "/legacy")
    {:ok, old_verify, _html} = live(build_conn(), "/legacy")
    assert has_element?(old_instruction, "#selected-issue-title", item_a.title)
    assert has_element?(old_resume, "#return-to-todo-UI-1")

    use_raw_scope(root, "legacy-b")
    scope_b = OperatorScope.observation_id()
    replace_board_scope(scope_b, item_b)

    old_instruction |> form("#issue-instruction-UI-1", %{"instruction" => %{"text" => "Old instruction"}}) |> render_submit()
    old_resume |> form("#return-to-todo-UI-1", %{"resume" => %{"note" => "Old return", "resolved" => "true"}}) |> render_submit()
    old_verify |> with_target(".operator-panel") |> render_click("verify", %{"id" => item_b.id})

    refute_receive {:control, :instruction, _}, 30
    refute_receive {:board_action, :return, _, _, _}, 30
    refute_receive {:board_action, :verify, _, _}, 30
    assert_eventually(fn -> has_element?(old_instruction, "#selected-issue-title", item_b.title) end)

    {:ok, fresh, _html} = live(build_conn(), "/legacy")
    fresh |> form("#issue-instruction-UI-1", %{"instruction" => %{"text" => "Fresh B instruction"}}) |> render_submit()
    assert_receive {:control, :instruction, %{"id" => "UI-1", "text" => "Fresh B instruction", "expected_scope" => ^scope_b}}
    assert has_element?(fresh, "[role=status]", "Instruction saved")
  end

  test "follows a confirmed run, keeps explicit selection and falls back to saved occurrence history", %{root: root} do
    runtime = start_runtime()
    history = start_endpoint(runtime, root)
    first = issue("UI-1", "Warehouse routing")
    second = issue("UI-2", "Station override", "In Progress")
    {:ok, first_run} = RunHistory.start_run(first, [], history)
    {:ok, second_run} = RunHistory.start_run(second, [], history)
    report = report()
    :ok = RunHistory.record_workflow(first_run, report, {"Plan completed", ""}, history)
    :ok = RunHistory.record(first_run, public_message("A public session update."), history)

    put_snapshot(runtime, %{snapshot() | running: [running(first, first_run, report), running(second, second_run)]})
    {:ok, view, _html} = live(build_conn(), "/factory")
    refresh(view)

    assert has_element?(view, "h1", "Real-time workflow view")
    assert has_element?(view, "#stage-plan", "Completed")
    assert has_element?(view, "#stage-audit", "Current")
    assert has_element?(view, "#stage-ship", "Unreported")
    assert has_element?(view, ".roster-agent", "Waiting for Product manager")
    assert has_element?(view, ".recent-events", "Agent update")
    assert has_element?(view, ".runtime-retry-list", "UI-3")
    view |> element("button[phx-value-id='plan']") |> render_click()
    assert has_element?(view, "#factory-inspector", "Observed")
    view |> element("button", "Activity log") |> render_click()
    assert has_element?(view, ".trace-log", "Plan completed")
    view |> element("button", "Plan & decisions") |> render_click()
    assert has_element?(view, ".trace-body", "Saved checkpoints")
    view |> element("button", "Follow session") |> render_click()
    assert has_element?(view, "#factory-inspector", "Readiness audit")
    view |> element("button", "View request") |> render_click()
    assert has_element?(view, "dialog", "Product manager")
    view |> element("[data-dialog-close]") |> render_click()
    view |> element("button", "Workflow definition") |> render_click()
    assert has_element?(view, "dialog .definition-list", "Readiness audit")
    view |> element("[data-dialog-close]") |> render_click()

    view |> form("#factory-run-form", %{"run" => second_run}) |> render_change()
    assert has_element?(view, ".issue-line", "UI-2")
    assert has_element?(view, ".graph-empty", "Workflow stages unreported")

    # A second updates is still visible while the explicitly selected attempt remains pinned.
    put_snapshot(runtime, %{snapshot() | running: [running(first, first_run, report), running(second, second_run)]})
    refresh(view)
    assert has_element?(view, ".issue-line", "UI-2")
    assert :ok = RunHistory.finish(second_run, :interrupted, history)
    put_snapshot(runtime, %{snapshot() | running: [running(first, first_run, report)]})
    refresh(view)
    assert has_element?(view, ".issue-line", "Saved session · Interrupted")

    view |> form("#factory-run-form", %{"run" => first_run}) |> render_change()
    view |> element(".main-nav a", "Agents") |> render_click()
    assert has_element?(view, ".agent-card", "Product manager")
    assert has_element?(view, ".agent-card-defined", "No activity reported")
    assert has_element?(view, ".agent-card-defined", "Publish the verification results.")
    view |> form("#factory-agent-search", %{"search" => "No matching person"}) |> render_change()
    assert has_element?(view, ".panel-empty", "No matching agents")
    view |> form("#factory-agent-search", %{"search" => "Product"}) |> render_change()
    view |> element(".agent-card", "Product manager") |> render_click()
    assert has_element?(view, "#factory-inspector", "Prioritize scope")

    put_snapshot(runtime, :unavailable)
    refresh(view)
    assert has_element?(view, ".notice", "Snapshot stale")
    assert has_element?(view, "#factory-inspector", "Product manager")
  end

  test "keeps scoped issue, filters, run history and exact stop confirmation across refresh", %{root: root} do
    first = issue("UI-1", "Warehouse routing")
    other = issue("UI-2", "Warehouse verification", "Done")
    start_board([first, other])
    runtime = start_runtime()
    history = start_endpoint(runtime, root)
    {:ok, first_run} = RunHistory.start_run(first, [], history)

    for idx <- 1..51, do: :ok = RunHistory.record(first_run, public_message("Public checkpoint #{idx}"), history)

    put_snapshot(runtime, %{snapshot() | running: [running(first, first_run, report())]})
    {:ok, view, _html} = live(build_conn(), "/factory/board?mode=all")
    refresh(view)

    assert has_element?(view, ".milestone-grid", "1/2 done")
    view |> element("button[phx-value-mode=board]") |> render_click()
    assert has_element?(view, ~s(.board-lane[aria-label="In Review"]), "No issues")
    assert has_element?(view, ~s(.board-lane[aria-label="Todo"]), "No issues")
    view |> element("button[phx-value-mode=all]") |> render_click()
    view |> element(".milestone", "Warehouse") |> render_click()
    view |> form("#factory-board-search", %{"search" => "Warehouse routing"}) |> render_change()
    refute has_element?(view, ".board-row-title", "Warehouse verification")
    view |> element(".board-row-title", "Warehouse routing") |> render_click()
    assert_patch(view, "/factory/board?issue=UI-1&milestone=milestone-a&mode=all&search=Warehouse+routing")
    assert has_element?(view, "dialog", "Saved blocker")
    assert has_element?(view, "dialog", "Verify the ticket layout.")
    assert has_element?(view, "dialog #factory-host-guard", "verified local workspace")
    assert has_element?(view, "dialog button[disabled]", "Run host E2E")
    view |> element("button", "Load older events") |> render_click()
    assert has_element?(view, ".issue-timeline", "Public checkpoint 1")
    view |> form("#factory-history-kind-form-UI-1", %{"kind" => "error"}) |> render_change()
    assert has_element?(view, "dialog", "No retained events match")
    view |> form("#factory-history-kind-form-UI-1", %{"kind" => "message"}) |> render_change()

    view |> form("#factory-instruction-form-UI-1", %{"text" => "Continue the approved scope."}) |> render_submit()
    assert_receive {:control, :instruction, %{"id" => "UI-1", "text" => "Continue the approved scope."}}
    assert_eventually(fn -> has_element?(view, "dialog", "Instruction saved") end)

    view |> element("button", "Stop current run") |> render_click()
    assert has_element?(view, ".issue-confirm", first_run)
    replacement = "replacement-attempt"
    put_snapshot(runtime, %{snapshot() | running: [running(first, replacement, report())]})
    refresh(view)
    assert has_element?(view, ".issue-result", "The attempt changed")
    render_click(view, "stop", %{"attempt" => first_run})
    refute_receive {:control, :stop, _}, 50

    view |> element("button", "Stop current run") |> render_click()
    view |> element("button", "Confirm stop") |> render_click()
    assert_receive {:control, :stop, %{"attempt_id" => "replacement-attempt", "id" => "UI-1"}}
    assert_eventually(fn -> has_element?(view, ".issue-run", "Held") end)
    assert has_element?(view, ".issue-result", "Intake paused")
    assert has_element?(view, ".board-row-title", "Warehouse routing")
    view |> element("[data-dialog-close]") |> render_click()
    refute has_element?(view, "dialog")
  end

  test "filters and pages project events, opens the matched event and checks two UTC periods", %{root: root} do
    runtime = start_runtime()
    history = start_endpoint(runtime, root)
    {:ok, run} = RunHistory.start_run(issue("UI-1", "Warehouse routing"), [], history)
    for idx <- 1..30, do: :ok = RunHistory.record(run, public_message("Fixture event #{idx}"), history)

    {:ok, view, _html} = live(build_conn(), "/factory/events")
    refresh(view)
    assert has_element?(view, ".ledger-foot", "25 events")
    view |> element("button", "Next page") |> render_click()
    assert has_element?(view, ".ledger-foot", "6 events")
    view |> element("button", "Previous page") |> render_click()
    assert has_element?(view, ".ledger-foot", "25 events")
    view |> element("button", "List") |> render_click()
    assert has_element?(view, ".event-list-entry")
    view |> form("#factory-event-filters", %{"search" => "event 29", "kind" => "message", "sort" => "oldest"}) |> render_change()
    assert has_element?(view, ".ledger-foot", "1 event")
    view |> element("button[aria-label='View event Agent update']") |> render_click()
    assert has_element?(view, "dialog .event-details", "Fixture event 29")
    view |> element("[data-dialog-close]") |> render_click()
    refute has_element?(view, "dialog")

    view |> element(".main-nav a", "Analytics") |> render_click()
    assert has_element?(view, ".panel h2", "Daily history unavailable")
    view |> form("#factory-period-form", %{"period" => "14"}) |> render_change()
    assert_patch(view, "/factory/analytics?period=14")
    assert has_element?(view, "#factory-period option[value='14'][selected]")
  end

  test "settings are gear-only, private pairing tokens are cleared, and read-only hides mutations", %{root: root} do
    runtime = start_runtime()
    start_endpoint(runtime, root)

    credentials = Path.join(root, "telegram.json")

    request = fn _token, method, _payload ->
      case method do
        "getMe" -> {:ok, %{"username" => "fixture_bot"}}
        "getUpdates" -> {:ok, []}
        _ -> {:ok, %{"message_id" => 12}}
      end
    end

    start_supervised!({OperatorTelegram, credentials_path: credentials, request: request})
    {:ok, view, _html} = live(build_conn(), "/factory")
    refresh(view)
    refute has_element?(view, ".main-nav a", "Settings")
    view |> element(".gear-link") |> render_click()
    assert has_element?(view, "#settings-panel-general", "Standalone workflow")
    view |> element(".settings-tab", "Runtime") |> render_click()
    assert has_element?(view, "#settings-panel-runtime", "Worker capacity")
    view |> element(".settings-tab", "Telegram") |> render_click()
    assert has_element?(view, "#factory-telegram-token[type='password']")
    assert has_element?(view, "#factory-telegram-setup .button-form.button-primary", "Connect dedicated bot")
    view |> form("#factory-telegram-setup", %{"token" => "invalid-secret"}) |> render_submit()
    assert_eventually(fn -> has_element?(view, "#factory-telegram-token-error", "could not verify") end)
    refute render(view) =~ "invalid-secret"
    token = "123456789:abcdefghijklmnopqrstuvwxyz_123456"
    view |> form("#factory-telegram-setup", %{"token" => token}) |> render_submit()
    assert_eventually(fn -> has_element?(view, "a", "Pair my private Telegram chat") end)
    refute render(view) =~ token
    view |> element("button", "Generate a new pairing link") |> render_click()
    assert_eventually(fn -> has_element?(view, ".settings-sample", "Pairing link renewed") end)
    assert has_element?(view, "#factory-browser-alerts")
  end

  test "managed Settings share the dashboard tabs and keep the paired test action", %{root: root} do
    authority = "SYMPHONY_MANAGER_AUTHORITY"
    manager_url = "SYMPHONY_MANAGER_URL"
    previous = Enum.map([authority, manager_url], &{&1, System.get_env(&1)})
    on_exit(fn -> Enum.each(previous, fn {key, value} -> restore_env(key, value) end) end)

    System.put_env(%{authority => Path.join(root, "authority.json"), manager_url => "http://127.0.0.1:4911"})
    runtime = start_runtime()
    start_endpoint(runtime, root)
    telegram = start_supervised!({OperatorTelegram, credentials_path: Path.join(root, "telegram.json")})

    {:ok, view, _html} = live(build_conn(), "/factory/settings?tab=workflow")
    refresh(view)
    assert has_element?(view, "#settings-tab-projects[aria-selected='true'][aria-controls='manager-projects']")
    assert has_element?(view, "#factory-managed-settings[data-origin='http://127.0.0.1:4911'][data-tab='projects']")
    refute has_element?(view, "#settings-tab-workflow")
    refute has_element?(view, "a", "Manage projects and connections")
    view |> element("#settings-tab-connections") |> render_click()
    assert_patch(view, "/factory/settings?tab=connections")
    assert has_element?(view, "#settings-tab-connections[aria-selected='true'][aria-controls='manager-connections']")
    view |> element("#settings-tab-telegram") |> render_click()
    assert has_element?(view, "#settings-tab-telegram[aria-selected='true'][aria-controls='manager-telegram']")
    refute has_element?(view, "#factory-telegram-setup")
    refute has_element?(view, "[phx-click=telegram_renew]")
    refute has_element?(view, "[phx-click=telegram_test]")

    System.put_env(manager_url, "https://example.invalid")
    {:ok, without_url, _html} = live(build_conn(), "/factory/settings?tab=telegram")
    refresh(without_url)
    assert has_element?(without_url, ".notice", "Project settings are unavailable")
    refute has_element?(without_url, "#factory-managed-settings")
    refute has_element?(without_url, "#factory-telegram-setup")
    refute has_element?(without_url, "[phx-click=telegram_renew]")

    # The shared receiver's send and reply behavior is covered by OperatorTelegramTest.
    :sys.replace_state(telegram, fn state ->
      credentials = %{
        "token" => "123456:fixture_token_for_dashboard",
        "username" => "fixture_bot",
        "chat_id" => 7,
        "user_id" => 7,
        "shared_receiver" => Path.join(root, "unused-fixture.sock")
      }

      %{state | credentials: credentials}
    end)

    refresh(view)
    assert has_element?(view, "[aria-label='Test the active chat'] [phx-click=telegram_test]", "Send test question")
    refute has_element?(view, "[phx-click=telegram_renew]")

    {:ok, legacy, _html} = live(build_conn(), "/legacy")
    assert has_element?(legacy, ".intake-bar a[href='/']", "Open dashboard")
    refute has_element?(legacy, "#telegram-settings")
    refute has_element?(legacy, ".intake-bar [phx-click=intake]")
  end

  test "read-only runtime preserves inspection without controls", %{root: root} do
    first = issue("UI-1", "Warehouse routing")
    start_board([first])
    runtime = start_runtime()
    start_endpoint(runtime, root, false)

    {:ok, view, _html} = live(build_conn(), "/factory/board?issue=UI-1")
    refresh(view)
    assert has_element?(view, "dialog", "Warehouse routing")
    assert has_element?(view, ".factory-intake-readonly", "Read-only")
    refute has_element?(view, "button", "Pause intake")
    refute has_element?(view, "button", "Run host E2E")
    refute has_element?(view, "#factory-instruction-form-UI-1")
    assert build_conn() |> get("/factory/design-system") |> response(404) == "Not Found"
    render_click(view, "intake", %{"action" => "pause"})
    refute_receive {:control, :pause, _}, 30
  end

  test "numbered owner request retains the winning receipt and pinned run while other activity continues", %{root: root} do
    first = issue("UI-1", "Warehouse routing")
    start_board([first])
    runtime = start_runtime()
    history = start_endpoint(runtime, root)
    {:ok, run} = RunHistory.start_run(first, [], history)

    request = %{
      kind: :numbered,
      status: :open,
      delivery: :live,
      request_id: "request-id",
      revision: "rev-1",
      issue_id: first.id,
      identifier: first.identifier,
      question: "Which ticket format should ship?",
      options: [%{id: "1", label: "Current design", description: "Ship only the verified layout."}, %{id: "2", label: "Add notes", description: "Validate the extra notes."}],
      recommended: "1",
      attempt_id: run,
      source_attempt_id: run,
      address: %{"issue_id" => first.id, "revision" => "rev-1"},
      receipt: nil,
      hold_id: nil,
      queue_allowed: false,
      answer_allowed: true
    }

    :sys.replace_state(runtime, &%{&1 | snapshot: %{snapshot() | running: [running(first, run, report())]}, requests: %{first.id => request}})
    {:ok, view, _html} = live(build_conn(), "/factory")
    refresh(view)
    assert has_element?(view, ".request-strip", "Waiting for owner")
    view |> element("button.request-action", "Review decision") |> render_click()
    assert has_element?(view, "dialog", "Ship only the verified layout.")
    assert has_element?(view, ".recommended", "Recommended")
    view |> form(".factory-request-answer", %{"answer" => "1"}) |> render_submit()
    assert_receive {:control, :request_reply, %{"address" => %{"issue_id" => "UI-1", "revision" => "rev-1"}, "answer" => "1", "source" => "browser"}}
    assert_eventually(fn -> has_element?(view, "dialog", "Answer saved · Waiting for worker") end)
    assert has_element?(view, "dialog", "Local browser")
    refute has_element?(view, "dialog button", "Save answer")
    assert has_element?(view, "#stage-audit", "Current")
  end

  test "holds an interrupted written request and requires an explicit matched successor action", %{root: root} do
    opts = [
      tracker_kind: "linear",
      tracker_endpoint: "http://127.0.0.1:1/graphql",
      tracker_project_slug: "fixture-project",
      workspace_root: root
    ]

    write_workflow_file!(Workflow.workflow_file_path(), opts)

    first = issue("UI-1", "Warehouse routing")
    start_board([first])
    runtime = start_runtime()
    history = start_endpoint(runtime, root)
    {:ok, run} = RunHistory.start_run(first, [], history)
    :ok = RunHistory.record_workflow(run, report(), nil, history)

    initial = %{
      kind: :written,
      status: :open,
      delivery: :live,
      request_id: "request-written",
      revision: "rev-stable",
      issue_id: first.id,
      identifier: first.identifier,
      question: "Which station owns this printer?",
      options: [],
      recommended: nil,
      attempt_id: run,
      source_attempt_id: run,
      address: %{"issue_id" => first.id, "revision" => "rev-stable"},
      receipt: nil,
      hold_id: nil,
      queue_allowed: false,
      answer_allowed: true
    }

    :sys.replace_state(runtime, &%{&1 | snapshot: %{snapshot() | running: [running(first, run, report())]}, requests: %{first.id => initial}})
    {:ok, view, _html} = live(build_conn(), "/factory/board?issue=UI-1")
    same_run_hold = %{snapshot().operator | holds: %{first.id => %{"reason" => "owner_request"}}}
    :sys.replace_state(runtime, &put_in(&1.snapshot.operator, same_run_hold))
    refresh(view)
    assert has_element?(view, ".issue-run .status", "Waiting for owner")
    assert has_element?(view, ".issue-run", "A protective hold prevents another attempt")
    refute has_element?(view, ".issue-run .status", "Held")
    assert has_element?(view, ".issue-run button", "Stop current run")
    render_patch(view, "/factory")
    view |> element("button", "Answer question") |> render_click()
    assert has_element?(view, ".factory-request-answer button[disabled]", "Save answer")
    assert has_element?(view, "textarea[name=answer][autofocus]")
    assert has_element?(view, ".request-origin", "Coordinator → Owner")
    assert has_element?(view, "#factory-draft-scope[data-owner-draft-scope]:not([data-owner-draft-scope=''])")
    family = SymphonyElixirWeb.FactoryRequests.draft_family(initial)
    assert render(view) =~ family
    view |> form(".factory-request-answer", %{"answer" => "Central"}) |> render_change()
    assert has_element?(view, ".factory-request-answer button:not([disabled])", "Save answer")

    assert :ok = RunHistory.finish(run, :interrupted, history)
    held = %{initial | status: :held, delivery: :held, hold_id: "hold-2", address: Map.put(initial.address, "hold_id", "hold-2")}
    operator = %{snapshot().operator | holds: %{first.id => %{"reason" => "owner_request"}}}
    :sys.replace_state(runtime, &%{&1 | snapshot: %{snapshot() | operator: operator}, requests: %{first.id => held}})
    refresh(view)
    assert has_element?(view, "dialog", "Held · Waiting for owner")
    assert has_element?(view, "dialog textarea", "Central")
    assert has_element?(view, ".runtime-strip", "Intake enabled")
    refute has_element?(view, "button", "Queue next run")

    view |> form(".factory-request-answer", %{"answer" => "Central"}) |> render_submit()
    assert_receive {:control, :request_reply, %{"address" => %{"hold_id" => "hold-2"}, "answer" => "Central"}}
    assert_eventually(fn -> has_element?(view, "dialog", "Answer saved · Waiting for next run") end)
    assert has_element?(view, "dialog", "Central")

    render_click(view, "queue_request", %{"scope" => current_token(0), "fingerprint" => "old-hold"})
    refute_receive {:control, :request_queue, _}, 20
    assert has_element?(view, "#factory-request-error", "request changed")

    view |> element("button", "Queue next run") |> render_click()
    assert_receive {:control, :request_queue, %{"address" => %{"hold_id" => "hold-2"}, "hold_id" => "hold-2"}}
    assert_eventually(fn -> has_element?(view, "dialog", "Next run queued") end)
    assert has_element?(view, ".runtime-strip", "Intake enabled")
    refute has_element?(view, "dialog button", "Queue next run")
    assert has_element?(view, "[phx-hook=DiscardOwnerDraft]")
  end

  test "pauses and resumes intake and distinguishes unavailable from a fresh idle snapshot", %{root: root} do
    start_board([issue("UI-1", "Warehouse routing")])
    runtime = start_runtime()
    start_endpoint(runtime, root)
    put_snapshot(runtime, :unavailable)

    {:ok, view, _html} = live(build_conn(), "/factory")
    refresh(view)
    assert has_element?(view, ".notice", "Runtime snapshot unavailable")
    refute has_element?(view, ".intake-button")
    put_snapshot(runtime, snapshot())
    send(view.pid, :observability_updated)
    send(view.pid, :observability_updated)
    refresh(view)

    for _ <- 1..5, do: send(view.pid, :runtime_tick)
    assert has_element?(view, ".graph-empty", "No active sessions")
    assert has_element?(view, ".issue-line", "Idle")

    assert has_element?(view, ".intake-button[data-state='open'][phx-disable-with='Pausing…']", "Pause intake")
    view |> element("button", "Pause intake") |> render_click()
    assert_receive {:control, :pause, %{}}
    assert_eventually(fn -> has_element?(view, ".runtime-strip", "Intake paused") end)
    assert has_element?(view, ".intake-button[data-state='paused'][phx-disable-with='Resuming…']", "Resume intake")
    view |> element("button", "Resume intake") |> render_click()
    assert_receive {:control, :continue_intake, %{}}
    assert_eventually(fn -> has_element?(view, ".runtime-strip", "Intake enabled") end)
  end

  test "retains verified native specialists when stage reporting is unavailable", %{root: root} do
    runtime = start_runtime()
    history = start_endpoint(runtime, root)
    first = issue("UI-1", "Warehouse routing")
    {:ok, run} = RunHistory.start_run(first, [], history)
    public_native = %{agents: [%{id: "native-child-456", parent_id: "native-root", role: nil, status: "working"}]}

    put_snapshot(runtime, %{snapshot() | running: [running(first, run, public_native)]})
    {:ok, view, _html} = live(build_conn(), "/factory")
    refresh(view)
    assert has_element?(view, ".graph-empty", "Workflow stages unreported")
    assert has_element?(view, ".roster-agent", "Verified specialist")
    assert has_element?(view, ".roster-agent", "Working")
    view |> element(".main-nav a", "Agents") |> render_click()
    assert has_element?(view, ".agent-card", "Role unreported")
    assert has_element?(view, ".agent-card", "hild-456")
    refute has_element?(view, ".agent-card-defined")
  end

  test "inspects configured agent roles while idle and keeps the selected definition when activity starts", %{root: root} do
    workflow = Workflow.workflow_file_path()
    frozen = File.read!("../workflows/WORKFLOW.md")
    [contract | _] = frozen |> String.trim_leading("---\n") |> String.split("\n---\n", parts: 2)
    definition = Jason.decode!(contract)["workflow_reporting"]
    [header, prompt] = workflow |> File.read!() |> String.split("\n---\n", parts: 2)
    File.write!(workflow, header <> "\nworkflow_reporting: " <> Jason.encode!(definition) <> "\n---\n" <> prompt)
    :ok = WorkflowStore.force_reload()
    runtime = start_runtime()
    history = start_endpoint(runtime, root)

    {:ok, view, _html} = live(build_conn(), "/factory/agents")
    refresh(view)
    assert has_element?(view, ".agent-card-defined", "No activity reported")
    view |> element("button[data-agent-id='role-planner']") |> render_click()
    assert has_element?(view, "#factory-agent-directory[data-selected-agent='role-planner']")
    assert has_element?(view, "#factory-inspector", "Planner")

    item = issue("UI-1", "Warehouse routing")
    {:ok, run} = RunHistory.start_run(item, [], history)
    {:ok, reported} = SymphonyElixir.WorkflowReporting.definition(definition)
    agent = %{id: "active-planner", role: "planner", parent_id: "root", status: "working"}
    active = Map.put(reported, :agents, [agent])
    put_snapshot(runtime, %{snapshot() | running: [running(item, run, active)]})
    refresh(view)

    assert has_element?(view, "button[data-agent-id='active-planner']", "Working")
    assert has_element?(view, "#factory-agent-directory[data-selected-agent='role-planner']")
    assert has_element?(view, "#factory-inspector", "Role definition")
  end

  test "formats available UTC times and retains older labels when a clock is unavailable" do
    assert FactoryComponents.utc_time("2026-11-18T20:30:00Z") == "Nov 18, 20:30 UTC"
    assert FactoryComponents.utc_time("Time unavailable") == "Time unavailable"
    assert FactoryComponents.utc_time(nil) == nil
  end

  test "reads registered evidence and shows distinct confirmed and uncertain work actions", %{root: root} do
    runtime = start_runtime()
    history = start_endpoint(runtime, root)
    workspace = Path.join(root, "UI-1")
    folder = Path.join(workspace, ".ai/work/fixture")
    File.mkdir_p!(folder)
    assert {"", 0} = System.cmd("git", ["init", "--quiet", workspace])
    File.write!(Path.join(folder, "evidence.md"), "Verified saved evidence")
    File.write!(Path.join(workspace, "saved.txt"), "Saved local change")

    first = issue("UI-1", "Warehouse routing")
    body = first.workpad <> "\n- Registered artifact folder: " <> folder
    item = %{first | workspace: workspace, workpad: body, artifacts: ["evidence.md", "gone.md"]}
    start_board_actions(item)
    {:ok, original} = RunHistory.start_run(item, [], history)
    for idx <- 1..101, do: :ok = RunHistory.record(original, public_message("Earlier workshop #{idx}"), history)
    :ok = RunHistory.finish(original, :completed, history)
    {:ok, latest} = RunHistory.start_run(item, [], history)

    %{operator: operator} = state = snapshot()
    put_snapshot(runtime, %{state | operator: %{operator | paused: true}})

    {:ok, view, _html} = live(build_conn(), "/factory/board?issue=UI-1")
    refresh(view)
    view |> element("button", "Refresh board") |> render_click()
    assert_receive :board_refreshed

    view |> form("#factory-history-run-form-UI-1", %{"run" => original}) |> render_change()
    assert has_element?(view, "#factory-history-run-form-UI-1 option[value='#{original}'][selected]")
    refute has_element?(view, "#factory-history-run-form-UI-1 option[value='#{latest}'][selected]")
    for _ <- 1..2, do: view |> element("button", "Load older events") |> render_click()
    assert has_element?(view, ".issue-timeline", "Earlier workshop 1")

    view |> element("button", "Read saved changes") |> render_click()
    assert_eventually(fn -> has_element?(view, "#factory-changes-UI-1 pre", "saved.txt") end)
    view |> element("button", "evidence.md") |> render_click()
    assert_eventually(fn -> has_element?(view, "#factory-artifacts-UI-1 pre", "Verified saved evidence") end)
    view |> element("button", "gone.md") |> render_click()
    assert_eventually(fn -> has_element?(view, "#factory-artifacts-UI-1 [role=status]", "unavailable") end)
    render_click(view, "inspect_artifact", %{"name" => "../outside"})
    assert has_element?(view, "#factory-artifacts-UI-1 [role=status]", "The artifact is unavailable")

    view |> element("button", "Run host E2E") |> render_click()
    assert_receive {:board_action, :verify, "UI-1", _revision}
    assert_eventually(fn -> has_element?(view, "#factory-verification-UI-1", "Host E2E check started") end)

    :sys.replace_state(OperatorBoard, &%{&1 | verify: {:error, :operator_call_unconfirmed}})
    view |> element("button", "Run host E2E") |> render_click()
    assert_receive {:board_action, :verify, "UI-1", _revision}
    assert_eventually(fn -> has_element?(view, "#factory-verification-UI-1", "could not confirm the action") end)

    form = "#factory-recovery-form-UI-1"
    fields = %{"confirmed" => "yes", "note" => "The ticket layout passed."}
    view |> form(form, fields) |> render_change()
    render_change(view, "recovery_draft", %{"issue_id" => "UI-1", "revision" => "old-revision", "note" => "Stale"})
    refresh(view)
    assert has_element?(view, form <> " textarea", "The ticket layout passed.")
    assert has_element?(view, form <> " input[name=confirmed][checked]")
    view |> form(form) |> render_submit()
    assert_receive {:board_action, :return, "UI-1", _revision, "The ticket layout passed."}
    assert_eventually(fn -> has_element?(view, "#factory-recovery-result-UI-1", "Issue moved to Todo") end)
    assert has_element?(view, "#factory-verification-UI-1", "could not confirm the action")
    assert has_element?(view, ".runtime-strip", "Intake paused")
  end

  test "validates saved session and event deep links against the issue and retained project", %{root: root} do
    runtime = start_runtime()
    history = start_endpoint(runtime, root)
    first = issue("UI-1", "Warehouse routing")
    other = issue("UI-2", "Station layouts")
    {:ok, first_run} = RunHistory.start_run(first, [], history)
    {:ok, other_run} = RunHistory.start_run(other, [], history)
    :ok = RunHistory.record(first_run, public_message("Older evidence"), history)

    {:ok, view, _html} = live(build_conn(), "/factory?session=#{first_run}&session_issue=UI-2")
    refresh(view)
    assert has_element?(view, ".notice", "session is no longer available")
    render_change(view, "select_run", %{"run" => "unknown"})
    refute has_element?(view, ".issue-line", "UI-1")
    render_click(view, "ignored_event", %{})

    event = "UI-1~UI-1~#{first_run}~2"
    render_patch(view, "/factory/events?kind=error&event=#{event}")
    assert has_element?(view, ".event-details", "Older evidence")
    assert has_element?(view, ".event-details .mono", first_run)
    render_patch(view, "/factory/events?issue=UI-2&run=#{other_run}&event=#{event}")
    refute has_element?(view, "dialog")
    assert has_element?(view, ".notice", "unavailable for the selected project run")
    render_patch(view, "/factory/events?event=UI-1~other-uuid~#{first_run}~2")
    refute has_element?(view, "dialog")
  end

  test "board cards move a current Backlog issue and link its blocked neighbour to the existing decision", %{root: root} do
    use_raw_scope(root, "board-move")
    runtime = start_runtime()
    start_endpoint(runtime, root)
    ready = issue("UI-1", "Ready for intake") |> Map.merge(%{move_blocker: nil, blocker: nil, stage: nil})
    waiting = issue("UI-2", "Waiting for a choice")
    workpad = workpad_question(waiting)
    {:ok, decision} = SymphonyElixir.OperatorDecision.parse(workpad)
    waiting = %{waiting | workpad: workpad, decision: decision, decision_status: "waiting_for_owner", move_blocker: :owner}
    blocked = issue("UI-3", "Blocked in Linear", "Blocked")
    start_board([ready, waiting, blocked])

    {:ok, view, _html} = live(build_conn(), "/factory/board?view=board")
    refresh(view)
    backlog = ".board-lane[aria-label=Backlog]"
    blocked_lane = ".board-lane[aria-label=Blocked]"
    assert has_element?(view, "#{blocked_lane} #board-card-UI-2", "Linear · Backlog")
    assert has_element?(view, "#{blocked_lane} #board-card-UI-3", "Blocked in Linear")
    refute has_element?(view, "#{blocked_lane} [phx-click=move_board_issue]")

    payload = %{"scope" => current_token(0), "id" => ready.id, "revision" => "earlier"}
    assert render_click(view, "move_board_issue", payload) =~ "The issue or project changed"
    refute_received {:board_move, _, _}

    args = %{"issue_id" => ready.id, "revision" => ready.revision}
    scope = OperatorScope.observation_id()
    stale = Map.put(args, "revision", "earlier")
    assert {:error, :stale_target} = OperatorOperations.browser(:move_to_todo, stale, Runtime, scope)

    assert {:error, :board_move_unconfirmed} =
             OperatorOperations.browser(:move_to_todo, args, :disconnected_runtime, scope)

    for {result, message} <- [
          {:ok, "Moved to Todo in Linear."},
          {{:error, :board_issue_blocked}, "Review the issue's blocker"},
          {{:error, :todo_state_unavailable}, "could not find one Todo state"},
          {{:error, :board_move_unconfirmed}, "Linear did not confirm"}
        ] do
      :sys.replace_state(Runtime, &Map.put(&1, :board_move, result))
      view |> element("#{backlog} button[phx-click=move_board_issue]:enabled") |> render_click()
      assert_receive {:board_move, scope, ^ready}
      assert scope == OperatorScope.observation_id()
      render_async(view)
      assert has_element?(view, "#factory-board-move-result", message)
    end

    render_click(view, "open_board_request", %{"issue" => "unavailable", "scope" => current_token(0)})
    refute has_element?(view, "dialog")
    view |> element("#{blocked_lane} button", "Review decision") |> render_click()
    assert has_element?(view, "dialog .request-origin", "Saved Workpad → Owner")
    assert has_element?(view, "dialog .recommended", "Recommended")
    assert has_element?(view, "dialog fieldset", "Wait for more checks")
  end

  test "accepts only a current Workpad choice within the verified raw browser scope", %{root: root} do
    opts = [
      tracker_kind: "linear",
      tracker_endpoint: "http://127.0.0.1:1/graphql",
      tracker_project_slug: "fixture-project",
      workspace_root: root
    ]

    write_workflow_file!(Workflow.workflow_file_path(), opts)
    runtime = start_runtime()
    start_endpoint(runtime, root)
    first = issue("UI-1", "Warehouse routing")
    body = workpad_question(first)
    {:ok, decision} = SymphonyElixir.OperatorDecision.parse(body)
    item = %{first | decision: decision, workpad: body, decision_status: "waiting_for_owner"}
    start_board_actions(item)

    {:ok, view, _html} = live(build_conn(), "/factory/board?issue=UI-1")
    refresh(view)
    view |> element("button.request-action", "Review decision") |> render_click()
    assert has_element?(view, ".request-origin", "Saved Workpad → Owner")
    assert has_element?(view, "fieldset", "Ship the verified current scope.")

    [request] = SymphonyElixirWeb.FactoryRequests.legacy(item, [])
    invalid_answer = answer_payload(request, "not-an-option", current_token(0))
    render_submit(view, "save_answer", invalid_answer)
    assert_eventually(fn -> has_element?(view, "#factory-request-error", "Enter a valid answer") end)

    changed = %{item | workpad_updated_at: "2026-11-18T22:00:00Z"}
    :sys.replace_state(OperatorBoard, &put_in(&1.board.issues, [changed]))
    refresh(view)
    refute has_element?(view, "form.factory-request-answer")
    assert has_element?(view, "[phx-hook=DiscardOwnerDraft]")
    assert has_element?(view, ".factory-result", "request changed")
  end

  test "clears private inputs and late results on A to B to A with the same issue and Workpad revision", %{root: root} do
    use_raw_scope(root, "project-a")
    scope_a = OperatorScope.observation_id()
    original = issue("UI-1", "Project A work")
    {:ok, decision} = SymphonyElixir.OperatorDecision.parse(workpad_question(original))
    issue_a = %{original | decision: decision, workpad: workpad_question(original)}

    start_board_actions(issue_a)
    runtime = start_runtime()
    history = start_endpoint(runtime, root)
    assert {:ok, attempt_a} = RunHistory.start_run(issue_a, [], history)
    assert :ok = RunHistory.record(attempt_a, public_message("Private retained A event"), history)

    {:ok, view, _html} = live(build_conn(), "/factory/board?issue=UI-1")
    refresh(view)
    recover = "#factory-recovery-form-UI-1"

    view |> form(recover, %{"note" => "Private unsent recovery note for A", "confirmed" => "yes"}) |> render_change()
    view |> element("button.request-action", "Review decision") |> render_click()
    [request_a] = FactoryRequests.legacy(issue_a, [])
    token_a = current_token(0)
    payload_a = answer_payload(request_a, "1", token_a)
    view |> form(".factory-request-answer", %{"answer" => "1"}) |> render_change()
    assert has_element?(view, ".factory-request-answer input[value='1'][checked]")
    assert has_element?(view, recover <> " textarea", "Private unsent recovery note for A")

    saved_receipt = %{
      id: "legitimate-receipt",
      answer: "A legitimate saved reply",
      source: "browser",
      recorded_at: "2026-11-18T20:30:00Z"
    }

    native = confirmed_native(issue_a, saved_receipt)
    older_runtime = %{snapshot() | running: [running(issue_a, attempt_a, report())]}

    :sys.replace_state(runtime, fn state ->
      Map.merge(state, %{snapshot: older_runtime, request_scope: scope_a, requests: %{issue_a.id => native}})
    end)

    use_raw_scope(root, "project-b")
    scope_b = OperatorScope.observation_id()
    issue_b = %{issue_a | title: "Project B work"}

    # Tracker and scheduler processes can still carry A's data while the configuration is already B.
    refresh(view)
    assert_patch(view, "/factory/board")
    refute has_element?(view, "dialog")
    refute has_element?(view, ".board-card", "Project A work")
    assert has_element?(view, ".notice", "Runtime snapshot unavailable")

    replace_board_scope(scope_b, issue_b)
    put_snapshot(runtime, %{older_runtime | scope_id: scope_b})
    refresh(view)
    assert has_element?(view, ".runtime-strip", "0 running")
    assert %{scope_id: ^scope_b, codex_totals: nil, rate_limits: nil} = :sys.get_state(view.pid).socket.assigns.payload

    view |> element(".board-card-open", "Project B work") |> render_click()
    refute has_element?(view, "dialog", "A legitimate saved reply")
    refute has_element?(view, "dialog", "Private retained A event")
    refute has_element?(view, "dialog", attempt_a)
    view |> element("button.request-action", "Review decision") |> render_click()
    [request_b] = FactoryRequests.legacy(issue_b, [])
    token_b = current_token(1)
    assert request_a.dom_id != request_b.dom_id
    assert has_element?(view, "dialog input[name=scope][value='#{token_b}']")
    refute has_element?(view, recover <> " input[name=confirmed][checked]")
    refute has_element?(view, recover <> " textarea", "Private unsent recovery note for A")

    render_change(view, "request_draft", answer_payload(request_b, "1", token_a))
    render_submit(view, "save_answer", answer_payload(request_b, "1", token_a))

    render_submit(view, "issue_recovery", %{
      "issue_id" => issue_b.id,
      "revision" => issue_b.revision,
      "note" => "Private A resolution",
      "confirmed" => "yes",
      "scope" => token_a
    })

    render_submit(view, "save_instruction", %{"issue_id" => issue_b.id, "text" => "Private A follow-up", "scope" => token_a})
    refute_receive {:board_action, :return, _, _, _}, 20
    refute_receive {:control, :instruction, _}, 20

    refute has_element?(view, ".factory-request-answer input[name=answer][checked]")
    assert has_element?(view, ".factory-request-answer button[disabled]", "Save answer")
    assert has_element?(view, ".notice", "runtime scope changed")

    late = {:ok, {:ok, %{name: "workpad-test.md", content: "Private artifact from A"}}}
    socket = :sys.get_state(view.pid).socket
    assert {:noreply, clean} = FactoryLive.handle_async({token_a, :artifact, issue_a.id}, late, socket)
    assert clean.assigns.inspection == nil

    use_raw_scope(root, "project-a")
    replace_board_scope(scope_a, issue_a)
    put_snapshot(runtime, snapshot())
    :sys.replace_state(runtime, &%{&1 | requests: %{}})
    refresh(view)
    assert_patch(view, "/factory/board")
    view |> element(".board-card-open", "Project A work") |> render_click()
    view |> element("button.request-action", "Review decision") |> render_click()
    assert has_element?(view, "dialog input[name=scope][value='#{current_token(2)}']")
    render_change(view, "request_draft", payload_a)
    refute has_element?(view, ".factory-request-answer input[name=answer][checked]")

    returned = :sys.get_state(view.pid).socket
    assert {:noreply, clean} = FactoryLive.handle_async({token_a, :artifact, issue_a.id}, late, returned)
    assert clean.assigns.inspection == nil

    :sys.replace_state(runtime, &%{&1 | requests: %{issue_a.id => native}})
    view |> element("dialog.factory-modal-request [data-dialog-close]") |> render_click()
    refresh(view)
    view |> element("button", "View request") |> render_click()
    assert has_element?(view, "dialog .decision-saved", "A legitimate saved reply")
    assert :sys.get_state(runtime).requests[issue_a.id].receipt == saved_receipt
  end

  defp replace_board_scope(scope, issue) do
    :sys.replace_state(OperatorBoard, &update_in(&1.board, fn board -> %{board | scope_id: scope, issues: [issue]} end))
  end

  defp confirmed_native(issue, receipt) do
    %{
      kind: :written,
      status: :answer_saved,
      delivery: :held,
      request_id: "native-current",
      revision: "1",
      issue_id: issue.id,
      identifier: issue.identifier,
      question: "Which station owns this work?",
      attempt_id: "attempt-a",
      source_attempt_id: "attempt-a",
      hold_id: "hold-a",
      answer_allowed: false,
      queue_allowed: true,
      receipt: receipt
    }
  end

  defp answer_payload(request, answer, scope) do
    %{"request" => request.dom_id, "fingerprint" => request.fingerprint, "answer" => answer, "scope" => scope}
  end

  defp current_token(epoch) do
    {:ok, %{id: id}} = OperatorScope.current()
    "#{id}:#{epoch}"
  end

  defp use_raw_scope(root, project) do
    opts = [
      tracker_kind: "linear",
      tracker_endpoint: "http://127.0.0.1:1/graphql",
      tracker_project_slug: project,
      workspace_root: root
    ]

    write_workflow_file!(Workflow.workflow_file_path(), opts)
  end

  defp workpad_question(item) do
    choices = [
      %{"id" => "1", "label" => "Release the ticket", "description" => "Ship the verified current scope."},
      %{"id" => "2", "label" => "Wait for more checks", "description" => "Keep the issue in Backlog."}
    ]

    question = Jason.encode!(%{id: "scope", question: "Which path should the operator take?", options: choices, recommended: "1"})

    fence = String.duplicate(<<96>>, 3)
    item.workpad <> "\n### Owner decision\n- Decision status: waiting for owner\n" <> fence <> "symphony-decision\n" <> question <> "\n" <> fence
  end

  defp start_board_actions(item) do
    board = %{
      scope_id: OperatorScope.observation_id(),
      issues: [item],
      updated_at: DateTime.to_iso8601(@at),
      error: nil,
      refreshing: false
    }

    args = %{board: board, test: self(), verify: :ok, resume: :ok, requeue: {:ok, %{paused: true}}}
    start_supervised!({BoardActions, args})
  end

  defp start_runtime do
    start_supervised!({Runtime, %{snapshot: snapshot(), requests: %{}, test: self()}})
    Runtime
  end

  defp start_endpoint(runtime, root, writable \\ true) do
    scope = fn ->
      if OperatorScope.observation_id() == :memory,
        do: {:ok, %{id: "factory-fixture", kind: :raw, root: root}},
        else: OperatorScope.current()
    end

    history = start_supervised!({RunHistory, name: FactoryHistory, path: Path.join(root, "history"), scope_resolver: scope})

    config =
      :symphony_elixir
      |> Application.get_env(Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("f", 64), orchestrator: runtime, operator_controls_enabled: writable, run_history: history)

    Application.put_env(:symphony_elixir, Endpoint, config)
    start_supervised!(Endpoint)
    history
  end

  defp start_board(issues) do
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, issues} end})
    assert_eventually(fn -> OperatorBoard.snapshot().updated_at end)
  end

  defp issue(identifier, title, state \\ "Backlog") do
    OperatorBoard.work_item(%{
      "id" => identifier,
      "identifier" => identifier,
      "title" => title,
      "updatedAt" => DateTime.to_iso8601(@at),
      "url" => "https://linear.app/fixture/issue/#{identifier}",
      "priority" => 2,
      "state" => %{"name" => state, "type" => Map.get(%{"Backlog" => "backlog", "Done" => "completed"}, state, "started")},
      "projectMilestone" => %{"id" => "milestone-a", "name" => "Warehouse"},
      "comments" => %{
        "nodes" => [
          %{
            "id" => "workpad-#{identifier}",
            "updatedAt" => DateTime.to_iso8601(@at),
            "body" => "## Symphony Workpad\n- Stage: Waiting\n- Next action: Verify the ticket layout.\n### Blocker\nStation format changed."
          }
        ]
      }
    })
  end

  defp running(issue, id, workflow \\ nil) do
    %{
      issue_id: issue.id,
      scope_id: OperatorScope.observation_id(),
      identifier: issue.identifier,
      issue_url: issue.url,
      state: issue.state,
      session_id: "thread-" <> issue.id,
      turn_count: 1,
      last_codex_event: :notification,
      last_codex_message: "Public activity",
      last_codex_timestamp: @at,
      codex_input_tokens: 4,
      codex_output_tokens: 8,
      codex_total_tokens: 12,
      started_at: @at,
      attempt_id: id,
      workflow: workflow
    }
  end

  defp report do
    at = DateTime.to_iso8601(@at)

    %{
      version: 1,
      current_occurrence_id: "occ-audit",
      stages: [
        %{id: "plan", label: "Plan", team: ["auditor"]},
        %{id: "audit", label: "Readiness audit", team: ["auditor", "product-manager"]},
        %{id: "ship", label: "Delivery", team: ["product-manager"]}
      ],
      roles: [
        %{id: "auditor", label: "Auditor", group: "QA", color: "violet", description: "Review scope.", output: "Report findings."},
        %{id: "product-manager", label: "Product manager", group: "Product", color: "peach", description: "Prioritize scope.", output: "Approve requirements."},
        %{id: "qa", label: "QA", group: "Verification", color: "teal", description: "Verify the release.", output: "Publish the verification results."}
      ],
      occurrences: [
        %{id: "occ-plan", stage_id: "plan", entered_at: at, finished_at: at, outcome: "completed"},
        %{id: "occ-audit", stage_id: "audit", entered_at: at, finished_at: nil, outcome: nil}
      ],
      agents: [
        %{id: "agent-1", role: "auditor", parent_id: "root", status: "waiting"},
        %{id: "agent-2", role: "product-manager", parent_id: "root", status: "working"}
      ],
      waits: [agent_wait()],
      coordinator_id: "root"
    }
  end

  defp agent_wait do
    %{
      id: "wait-1",
      revision: "rev-1",
      occurrence_id: "occ-audit",
      requester_id: "agent-1",
      responder_id: "agent-2",
      question: "Review the release scope.",
      status: "open"
    }
  end

  defp snapshot do
    scope = OperatorScope.observation_id()

    %{
      scope_id: scope,
      diagnostic_scope: scope,
      running: [],
      blocked: [],
      retrying: [%{scope_id: scope, issue_id: "UI-3", identifier: "UI-3", attempt: 2, due_in_ms: 1_000, error: "Retry fixture"}],
      codex_totals: %{input_tokens: 4, output_tokens: 8, total_tokens: 12, seconds_running: 42.5},
      operator: %{paused: false, holds: %{}, error: nil, instructions: %{}},
      rate_limits: %{"primary" => %{"remaining" => 11}},
      queue_review: %{status: "idle", message: "Waiting to review the backlog."}
    }
  end

  defp public_message(text) do
    %{event: :notification, timestamp: @at, payload: %{"method" => "item/completed", "params" => %{"item" => %{"type" => "agentMessage", "text" => text}}}}
  end

  defp refresh(view) do
    send(view.pid, :runtime_refresh)
    render(view)
  end

  defp put_snapshot(runtime, snapshot), do: :sys.replace_state(runtime, &%{&1 | snapshot: snapshot})

  defp assert_eventually(predicate, tries \\ 50)
  defp assert_eventually(predicate, 0), do: assert(predicate.())

  defp assert_eventually(predicate, tries) do
    unless predicate.() do
      Process.sleep(10)
      assert_eventually(predicate, tries - 1)
    end
  end
end
