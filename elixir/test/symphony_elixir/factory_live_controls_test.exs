defmodule SymphonyElixirWeb.FactoryLiveControlsTest do
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Socket
  alias SymphonyElixir.{OperatorBoard, OperatorDecision, OperatorScope}
  alias SymphonyElixir.{OperatorState, OperatorTelegram, PathSafety, RunHistory}
  alias SymphonyElixirWeb.{Endpoint, FactoryLive, FactoryRequests, Router}

  @endpoint Endpoint
  @current ~U[2026-11-18 20:30:00Z]
  @revision "2026-11-18T20:30:00Z"
  @issue_id "CONTROL-1"
  @attempt "attempt-current"
  @legacy_operation "57261c1d-7fda-457a-a6b8-abcd01234567"

  defmodule Boundary do
    use GenServer

    def start_link({name, state}), do: GenServer.start_link(__MODULE__, state, name: name)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(:snapshot, _from, state), do: {:reply, state.snapshot, state}

    def handle_call({:operator_control, :request_list, %{"expected_scope" => scope}}, _from, state) do
      result =
        case {state.snapshot.scope_id, state.requests} do
          {^scope, {:ok, requests}} -> {:ok, Map.put(requests, :scope_id, scope)}
          {^scope, error} -> error
          _ -> {:error, :scope_unavailable}
        end

      {:reply, result, state}
    end

    def handle_call({:operator_control, :decision_operation_list, _scope}, _from, state),
      do: {:reply, {:ok, state.operations}, state}

    def handle_call({:operator_control, :decision_operation_get, %{"id" => id} = params}, _from, state) do
      send(state.test, {:runtime_action, :decision_operation_get, params})

      case state.replies[:decision_operation_get] do
        {:ok, %{"id" => ^id} = operation} ->
          {:reply, {:ok, operation}, %{state | operations: [operation]}}

        error ->
          {:reply, error || {:error, :decision_operation_not_found}, state}
      end
    end

    def handle_call({:operator_control, :instruction, params}, from, %{replies: %{instruction: :deferred}} = state) do
      send(state.test, {:instruction_admitted, params, from})
      {:noreply, state}
    end

    def handle_call({:operator_control, action, params}, _from, state) do
      send(state.test, {:runtime_action, action, params})
      {:reply, Map.get(state.replies, action, {:error, :stale_target}), state}
    end

    def handle_call({:decision_reservation, action, id, token}, _from, state) do
      send(state.test, {:decision_reservation, action, id, token})
      {:reply, Map.get(state.replies, :reservation, {:error, :reservation_unavailable}), state}
    end

    def handle_call({:requeue_review, %{id: id, revision: revision}, hold, note, _query}, _from, state) do
      send(state.test, {:board_action, :requeue, id, revision, hold, note})

      if match?({:ok, _}, state.requeue) do
        :sys.replace_state(__MODULE__, &update_in(&1.snapshot.operator.holds, fn holds -> Map.delete(holds, id) end))
      end

      {:reply, state.requeue, state}
    end

    def handle_call({:verify, id, revision, :browser, scope}, from, %{verify: :deferred} = state) do
      send(state.test, {:verification_admitted, id, revision, scope, from})
      {:noreply, state}
    end

    def handle_call({:verify, id, revision, :browser, _scope}, _from, state) do
      send(state.test, {:board_action, :verify, id, revision})
      {:reply, {:error, :stale_target}, state}
    end

    def handle_call({:resume_target, id, revision, note, {:interactive, _scope}}, _from, state) do
      send(state.test, {:board_action, :return, id, revision, note})
      {:reply, {:error, :stale_target}, state}
    end

    @impl true
    def handle_cast(:refresh, state), do: {:noreply, state}
  end

  setup do
    previous = Application.get_env(:symphony_elixir, Endpoint)
    on_exit(fn -> Application.put_env(:symphony_elixir, Endpoint, previous) end)
    {:ok, root} = PathSafety.canonicalize(Path.dirname(Workflow.workflow_file_path()))
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory", workspace_root: root)
    %{root: root}
  end

  test "the browser sends a Telegram test only through its paired bot and reports a refused delivery", %{root: root} do
    start_dashboard(root)
    transport = start_paired_bot(root)
    {:ok, view, _html} = live(build_conn(), "/factory/settings?tab=telegram")
    refresh(view)
    assert has_element?(view, ".settings-readout", "Connected")

    view |> element("button", "Send test question") |> render_click()
    assert_receive {:telegram_send, %{"chat_id" => 7, "text" => question}}
    assert question =~ "TEST ONLY"
    assert render_async(view) =~ "Test question sent. Answer it in your paired private Telegram chat."
    assert %{last_test: %{status: "pending"}} = OperatorTelegram.snapshot()
    refresh(view)
    assert has_element?(view, "#settings-panel-telegram [role=status] strong", "Test question · Pending")

    Agent.update(transport, fn _ -> {:error, :fixture_transport_refused} end)
    view |> element("button", "Send test question") |> render_click()
    assert_receive {:telegram_send, %{"chat_id" => 7}}
    assert render_async(view) =~ "The test question could not be sent. Check the private pairing."
    assert has_element?(view, ".runtime-strip", "Intake enabled")
    refute_receive {:runtime_action, _, _}, 20

    stop_supervised!(OperatorTelegram)

    capture_log(fn ->
      render_click(view, "telegram_renew", %{})
      assert render_async(view) =~ "Pairing could not be renewed. Check the bot connection."
    end)
  end

  test "setup shows an actionable error and opens only the Workflow tab", %{root: root} do
    pin_profile(setup_project(root))
    start_dashboard(root)

    for base <- ["", "/factory"] do
      path = if base == "", do: "/", else: base
      {:ok, overview, _} = live(build_conn(), path)
      assert has_element?(overview, "[role=alert]", "Workflow settings required")

      assert has_element?(
               overview,
               ~s(#factory-workflow-settings-link[href="#{base}/settings?tab=workflow#workflow-settings-heading"]),
               "Open Workflow settings"
             )

      refute has_element?(overview, ".main-nav")
      refute has_element?(overview, "button", "Pause intake")
      refute has_element?(overview, "[role=status]", "Loading runtime snapshot")
      render_click(overview, "refresh_board", %{})
      send(overview.pid, :observability_updated)
      send(overview.pid, :runtime_refresh)
      refute_receive :board_refreshed

      {:ok, settings, _} = live(build_conn(), base <> "/settings?tab=workflow")
      assert has_element?(settings, "#settings-tab-workflow[aria-selected=true]")
      assert has_element?(settings, "#workflow-settings-heading[tabindex='-1']", "Workflow")
      assert has_element?(settings, "label[for=factory-workflow-board]", "Linear project slug ID")
      assert has_element?(settings, "label[for=factory-promote-backlog]", "Promote Backlog issues")
      assert has_element?(settings, "#factory-workflow-settings [phx-disable-with='Saving…']")
      refute has_element?(settings, "#settings-tab-telegram")
      refute has_element?(settings, "#factory-browser-alerts")
    end
  end

  test "a setup save requires the same local tab, form token, and settings revision", %{root: root} do
    project = setup_project(root)
    pin_profile(project)
    start_dashboard(root)
    {:ok, settings, _} = live(build_conn(), "/settings")
    refute has_element?(settings, "#factory-workflow-board[readonly]")

    render_submit(settings, "save_workflow_settings", %{})
    assert has_element?(settings, "#factory-workflow-settings [role=alert]", "Enter a valid Linear project slug ID and try again.")

    render_submit(settings, "save_workflow_settings", %{
      "workflow_scope" => "made-up-token",
      "revision" => "made-up-revision",
      "linear_project" => "sample-board",
      "promote_backlog" => "true"
    })

    assert has_element?(settings, "#factory-workflow-settings [role=alert]", "Reopen Workflow settings on the local dashboard before saving.")
    refute File.exists?(Path.join(root, ".ai/workflow.json"))
  end

  test "read-only setup displays project workflow values without controls", %{root: root} do
    project = Map.put(setup_project(root), "linear_project", "sample-board")
    pin_profile(project)
    start_dashboard(root, controls: false)
    {:ok, settings, _} = live(build_conn(), "/settings?tab=workflow")
    assert has_element?(settings, "#settings-panel-workflow dd", "sample-board")
    assert has_element?(settings, "#settings-panel-workflow dd", "Off")
    refute has_element?(settings, "#factory-workflow-settings")
  end

  test "a missing file in the running dashboard blocks pickup and keeps the pause control", %{root: root} do
    pin_profile(Map.delete(setup_project(root), "setup_required"))
    start_dashboard(root)
    {:ok, view, _html} = live(build_conn(), "/factory")
    refresh(view)

    assert has_element?(view, ".runtime-strip", "Pickup blocked")
    assert has_element?(view, "button", "Pause intake")
    assert has_element?(view, "#factory-workflow-settings-link", "Open Workflow settings")

    render_patch(view, "/factory/settings?tab=workflow")
    assert has_element?(view, "#settings-tab-workflow[aria-selected=true]")
    assert has_element?(view, "#settings-tab-telegram")
  end

  test "a standalone workflow uses General for the project Workflow tab URL", %{root: root} do
    start_dashboard(root)
    {:ok, view, _} = live(build_conn(), "/settings?tab=workflow")
    assert has_element?(view, "#settings-tab-general[aria-selected=true]")
    refute has_element?(view, "#settings-tab-workflow")
  end

  test "saving setup writes the selected board and rejects a stale form from another tab", %{root: root} do
    project = git_setup_project(root)
    state = project["state_root"]
    File.mkdir!(state)
    File.chmod!(state, 0o700)
    status = Path.join(state, "setup-fixture")
    File.write!(status, "Waiting for the project's Linear API key.")
    project = Map.put(project, "setup_status_file", status)
    pin_profile(project)
    start_dashboard(root)
    {:ok, settings, _} = live(build_conn(), "/settings?tab=workflow")
    {:ok, stale, _} = live(build_conn(), "/factory/settings?tab=workflow")

    settings
    |> form("#factory-workflow-settings", %{"linear_project" => "Other Board"})
    |> render_submit()

    assert has_element?(settings, "#factory-workflow-settings [role=alert]")
    assert has_element?(settings, "#factory-workflow-board[value='Other Board']")
    refute File.exists?(Path.join(project["repository"], ".ai/workflow.json"))

    settings
    |> form("#factory-workflow-settings", %{"linear_project" => "sample-board", "promote_backlog" => "true"})
    |> render_submit()

    assert has_element?(settings, "#factory-workflow-settings [role=status]", "Workflow settings saved.")
    assert has_element?(settings, "#factory-promote-backlog[checked]")
    path = Path.join(project["repository"], ".ai/workflow.json")
    data = File.read!(path)
    assert %{"linear" => %{"projectSlug" => "sample-board"}, "symphony" => %{"promoteBacklog" => true}} = Jason.decode!(data)

    {:ok, overview, _} = live(build_conn(), "/")
    assert has_element?(overview, "main [role=status]", "Waiting for the project's Linear API key.")
    refute has_element?(overview, "#factory-workflow-settings-link")

    stale
    |> form("#factory-workflow-settings", %{"linear_project" => "different-board"})
    |> render_submit()

    assert has_element?(stale, "#factory-workflow-settings [role=alert]", "Workflow settings changed.")
    assert has_element?(stale, "#factory-workflow-board[value='sample-board']")
    assert has_element?(stale, "#factory-promote-backlog[checked]")
    assert File.read!(path) == data
  end

  test "read-only settings reject direct Telegram mutations without altering the paired chat", %{root: root} do
    start_dashboard(root, controls: false)
    _transport = start_paired_bot(root)
    {:ok, view, _html} = live(build_conn(), "/factory/settings?tab=telegram")
    refresh(view)
    assert has_element?(view, ".settings-readout", "Connected")
    refute has_element?(view, "[phx-click=telegram_test]")
    refute has_element?(view, "[phx-click=telegram_renew]")

    render_click(view, "telegram_test", %{})
    render_click(view, "telegram_renew", %{})
    render_submit(view, "telegram_setup", %{"token" => "123:fixture-token-never-written"})
    render_async(view)
    refute_receive {:telegram_send, _}, 20
    assert %{status: "connected", pairing_url: nil, last_test: nil} = OperatorTelegram.snapshot()
  end

  test "a held profile queues the matched revision, distinguishes refused and uncertain writes, and rejects missing confirmation", %{root: root} do
    profile = %{"id" => "fixture-controls", "name" => "Controls lab", "verification" => []}
    pin_profile(profile)
    item = issue(root)
    hold = %{"reason" => "awaiting_review", "held_at" => @revision}
    operator = %{paused: true, holds: %{@issue_id => hold}, instructions: %{}, error: nil}
    snapshot = %{snapshot() | operator: operator}
    start_dashboard(root, item: item, snapshot: snapshot)
    {:ok, view, _html} = live(build_conn(), "/factory/board?issue=#{@issue_id}")
    assert has_element?(view, ".issue-run", "Held")
    assert has_element?(view, ".runtime-strip", "Intake paused")
    form = "#factory-recovery-form-#{@issue_id}"
    feedback = "#factory-recovery-result-#{@issue_id}"
    note = "Use the saved checkpoint."
    view |> form(form, %{"confirmed" => "yes", "note" => note}) |> render_change()
    assert has_element?(view, form <> " textarea", note)

    render_change(view, "recovery_draft", %{
      "issue_id" => @issue_id,
      "revision" => "retired-revision",
      "hold_id" => @revision,
      "note" => "Note from the old checkpoint",
      "confirmed" => "yes"
    })

    assert has_element?(view, form <> " textarea", note)
    refute has_element?(view, form <> " textarea", "Note from the old checkpoint")

    for {result, message} <- [
          {{:error, :review_hold_changed}, "The recovery action was refused."},
          {{:error, :operator_call_unconfirmed}, "The runtime could not confirm the action."}
        ] do
      :sys.replace_state(OperatorBoard, &%{&1 | requeue: result})
      view |> form(form, %{"confirmed" => "yes", "note" => note}) |> render_submit()
      assert_receive {:board_action, :requeue, @issue_id, @revision, @revision, ^note}
      render_async(view)
      assert has_element?(view, feedback, message)
      assert has_element?(view, ".runtime-strip", "Intake paused")
    end

    render_submit(view, "issue_recovery", %{"issue_id" => @issue_id, "revision" => @revision, "note" => "Missing checkbox"})
    assert has_element?(view, feedback, "confirmation is incomplete")
    refute_receive {:board_action, _, _, _, _, _}, 20

    :sys.replace_state(OperatorBoard, &%{&1 | requeue: {:ok, %{paused: true}}})
    view |> form(form, %{"confirmed" => "yes", "note" => note}) |> render_submit()
    assert_receive {:board_action, :requeue, @issue_id, @revision, @revision, ^note}
    render_async(view)
    refute has_element?(view, form)
    assert has_element?(view, feedback, "Next run queued for the registered worktree. Intake is paused.")
    assert has_element?(view, ".runtime-strip", "Intake paused")
  end

  test "stop confirmation survives a fresh read, cancels cleanly and handles malformed or unconfirmed attempts", %{root: root} do
    item = issue(root)
    start_dashboard(root, item: item, snapshot: %{snapshot() | running: [active_run(item)]})
    {:ok, view, _html} = live(build_conn(), "/factory/board?issue=#{@issue_id}")
    view |> element("button", "Stop current run") |> render_click()
    refresh(view)
    assert has_element?(view, ".issue-confirm", @attempt)

    view |> element("button", "Cancel") |> render_click()
    refute has_element?(view, ".issue-confirm")
    assert has_element?(view, "button", "Stop current run")

    render_click(view, "stop", %{"attempt" => nil})
    assert has_element?(view, ".issue-result", "The attempt changed")
    render_click(view, "ask_stop", %{"attempt" => "unrelated-run"})
    assert has_element?(view, ".issue-result", "The selected attempt is unavailable")
    render_click(view, "verify", %{"revision" => "old-revision"})
    assert has_element?(view, "#factory-verification-#{@issue_id} [role=status]", "The target changed")
    refute_receive {:runtime_action, :stop, _}, 20
    refute_receive {:board_action, :verify, _id, _revision}, 20

    :sys.replace_state(Boundary, &put_in(&1.replies[:stop], {:error, :operator_call_unconfirmed}))
    view |> element("button", "Stop current run") |> render_click()
    view |> element("button", "Confirm stop") |> render_click()
    assert_receive {:runtime_action, :stop, %{"id" => @issue_id, "attempt_id" => @attempt}}
    assert render_async(view) =~ "The runtime could not confirm the action."
    assert has_element?(view, ".issue-run", "Running")
    assert has_element?(view, ".runtime-strip", "Intake enabled")
  end

  test "a real in-flight verification reply observes a raw scope change before rendering a result", %{root: root} do
    scope_a = raw_tracker(root, "controls-a")
    item_a = %{issue(root) | title: "Scope A verification"}
    options = [item: item_a, snapshot: idle_paused_snapshot(), verify: :deferred, replies: %{instruction: :deferred}]
    start_dashboard(root, options)
    {:ok, view, _html} = live(build_conn(), "/factory/board?issue=#{@issue_id}")
    assert has_element?(view, ".issue-title", "Scope A verification")
    token_a = "#{scope_a}:0"
    assert has_element?(view, "[phx-click=verify][phx-value-scope='#{token_a}']")

    view |> element("button", "Run host E2E") |> render_click()
    assert_receive {:verification_admitted, @issue_id, @revision, ^scope_a, {job, _tag} = response}
    assert Process.alive?(job)
    assert has_element?(view, "[phx-click=verify][disabled]", "Starting check")

    instruction = "Use the original source only."
    view |> form("#factory-instruction-form-#{@issue_id}", %{"text" => instruction}) |> render_submit()

    expected = %{"id" => @issue_id, "text" => instruction, "expected_scope" => scope_a}
    assert_receive {:instruction_admitted, ^expected, {pending, _tag} = pending_reply}
    monitor = Process.monitor(pending)

    scope_b = raw_tracker(root, "controls-b")
    assert scope_a != scope_b
    item_b = %{item_a | title: "Scope B verification"}
    replace_scope([item_b])

    GenServer.reply(response, :ok)
    render_async(view)
    assert_patch(view, "/factory/board")
    assert_receive {:DOWN, ^monitor, :process, ^pending, _reason}
    GenServer.reply(pending_reply, {:ok, %{}})
    refute has_element?(view, "dialog")
    assert has_element?(view, ".notice", "Runtime scope changed")

    view |> element(".board-card-open", "Scope B verification") |> render_click()
    assert has_element?(view, ".issue-title", "Scope B verification")
    refute has_element?(view, "#factory-verification-#{@issue_id}", "Host E2E check started")
    refute has_element?(view, "#factory-instructions-#{@issue_id}", "Instruction saved")
    refute has_element?(view, "#factory-instructions-#{@issue_id}", instruction)

    render_click(view, "verify", %{"issue_id" => @issue_id, "revision" => @revision, "scope" => token_a})
    assert has_element?(view, ".notice", "The runtime scope changed")
    refute_receive {:verification_admitted, _, _, _, _}, 20

    view |> element("button", "Run host E2E") |> render_click()
    assert_receive {:verification_admitted, @issue_id, @revision, ^scope_b, response_b}
    GenServer.reply(response_b, :ok)
    render_async(view)
    assert has_element?(view, "#factory-verification-#{@issue_id}", "Host E2E check started")
  end

  test "the first stale form event reloads the raw scope and later navigation preserves safe tab selection", %{root: root} do
    original = raw_tracker(root, "first-operator-scope")
    item = issue(root)
    start_dashboard(root, item: item, snapshot: idle_paused_snapshot(), verify: :deferred)
    {:ok, view, _html} = live(build_conn(), "/factory/board?issue=#{@issue_id}&mode=all")
    assert has_element?(view, ".issue-title", "Original revision")

    raw_tracker(root, "second-operator-scope")
    replace_scope([%{item | title: "Current revision"}])
    stale = %{"issue_id" => @issue_id, "revision" => @revision, "scope" => "#{original}:0"}
    render_click(view, "verify", stale)
    assert_patch(view, "/factory/board?mode=all")
    assert has_element?(view, ".notice", "Runtime scope changed. Reopen the item for the current project.")
    assert has_element?(view, ".board-row-title", "Current revision")
    refute has_element?(view, "dialog")
    refute_receive {:verification_admitted, _, _, _, _}, 20

    third = raw_tracker(root, "third-operator-scope")
    replace_scope([])
    render_patch(view, "/factory/settings?tab=runtime")
    assert has_element?(view, "#settings-tab-runtime[aria-selected=true]")
    assert has_element?(view, "#factory-draft-scope[data-owner-draft-scope='#{third}']")
  end

  test "disconnected navigation drops a private issue if the raw scope changes during the initial mount", %{root: root} do
    original = raw_tracker(root, "initial-disconnected-scope")
    start_dashboard(root, item: issue(root), controls: false)

    socket = %Socket{
      endpoint: Endpoint,
      view: FactoryLive,
      router: Router,
      private: %{lifecycle: FactoryLive.__live__().lifecycle, live_temp: %{}},
      assigns: %{__changed__: %{}, live_action: :board}
    }

    assert {:ok, mounted} = FactoryLive.mount(%{}, %{}, socket)
    assert mounted.assigns.draft_scope == original
    current = raw_tracker(root, "reloaded-disconnected-scope")

    params = %{"issue" => @issue_id, "mode" => "all"}
    url = "http://localhost/factory/board?issue=#{@issue_id}&mode=all"
    assert {:noreply, changed} = FactoryLive.handle_params(params, url, mounted)
    assert changed.assigns.draft_scope == current
    assert changed.assigns.params.query == %{"mode" => "all"}
    assert changed.assigns.scope_epoch == 1
    assert changed.assigns.issue == nil
    assert changed.redirected == nil
  end

  test "native request errors preserve the written draft, pending receipt and exact hold until fresh evidence arrives", %{root: root} do
    item = issue(root)
    held = native_request()
    start_dashboard(root, item: item, requests: %{@issue_id => held})
    {:ok, view, _html} = live(build_conn(), "/factory/board?issue=#{@issue_id}")
    view |> element("button.request-action", "Answer question") |> render_click()
    assert_patch(view, "/factory/board?issue=#{@issue_id}&request=#{FactoryRequests.present(held).dom_id}")
    draft = "Keep the durable checkpoint."
    view |> form(".factory-request-answer", %{"answer" => draft}) |> render_change()

    render_click(view, "queue_request", %{"fingerprint" => FactoryRequests.present(held).fingerprint})
    assert has_element?(view, "#factory-request-error", "This request can no longer accept that action.")
    refute_receive {:runtime_action, :request_queue, _}, 20

    for {code, message} <- [
          {:operator_call_unconfirmed, "Answer status unconfirmed"},
          {:stale_request, "The request or hold changed"},
          {:request_store_unavailable, "The runtime could not confirm the answer"}
        ] do
      :sys.replace_state(Boundary, &put_in(&1.replies[:request_reply], {:error, code}))
      view |> form(".factory-request-answer", %{"answer" => draft}) |> render_submit()
      assert_receive {:runtime_action, :request_reply, %{"answer" => ^draft, "address" => %{"hold_id" => "hold-lab"}}}
      assert render_async(view) =~ message
      assert has_element?(view, "dialog textarea", draft)
    end

    saved = %{held | status: :answer_saved, answer_allowed: false, queue_allowed: true, receipt: native_receipt(draft)}
    put_requests(%{@issue_id => saved})
    refresh(view)
    assert has_element?(view, "dialog [data-receipt]", draft)

    for {code, message} <- [
          {:operator_call_unconfirmed, "The runtime could not confirm whether the next run was queued"},
          {:request_store_unavailable, "The current hold could not be queued"}
        ] do
      :sys.replace_state(Boundary, &put_in(&1.replies[:request_queue], {:error, code}))
      view |> element("button", "Queue next run") |> render_click()
      assert_receive {:runtime_action, :request_queue, %{"hold_id" => "hold-lab", "address" => %{"issue_id" => @issue_id}}}
      assert render_async(view) =~ message
      assert has_element?(view, "dialog [data-receipt]", draft)
      assert has_element?(view, "dialog [data-dialog-result]", "Waiting for next run")
    end

    :sys.replace_state(Boundary, &%{&1 | requests: {:error, :read_unavailable}})
    refresh(view)
    assert has_element?(view, "dialog [data-receipt]", draft)
    refute has_element?(view, "dialog button", "Queue next run")

    put_requests(%{})
    refresh(view)
    assert has_element?(view, "dialog [phx-hook=DiscardOwnerDraft]")
    refute has_element?(view, "dialog button", "Queue next run")
  end

  test "legacy workpad inspection checks the original operation and uses guarded browser reservation for a refreshed question", %{root: root} do
    raw_tracker(root)
    item = issue(root)
    start_dashboard(root, item: item, operations: [saved_operation()])
    {:ok, view, _html} = live(build_conn(), "/factory/board?issue=#{@issue_id}")
    view |> element("button", "View request") |> render_click()
    assert has_element?(view, "dialog", "Check the original decision")
    :sys.replace_state(Boundary, &put_in(&1.replies[:decision_operation_get], {:error, :decision_operation_not_found}))
    view |> element("button", "Check answer status") |> render_click()
    assert_receive {:runtime_action, :decision_operation_get, %{"id" => @legacy_operation, "scope" => _scope}}
    assert render_async(view) =~ "Answer status unconfirmed. The existing receipt remains available"

    :sys.replace_state(Boundary, &%{&1 | operations: []})
    refresh(view)
    assert has_element?(view, "dialog [phx-hook=DiscardOwnerDraft]")
    view |> element("dialog [phx-click=close_request]") |> render_click()

    updated = decision_issue(root)
    :sys.replace_state(OperatorBoard, &put_in(&1.snapshot.issues, [updated]))
    refresh(view)
    view |> element("button.request-action", "Review decision") |> render_click()
    assert has_element?(view, "dialog", "Choose the confirmed checkpoint")
    view |> form(".factory-request-answer", %{"answer" => "1"}) |> render_change()
    view |> form(".factory-request-answer", %{"answer" => "1"}) |> render_submit()
    assert_receive {:decision_reservation, :acquire, @issue_id, operation} when is_binary(operation)
    assert render_async(view) =~ "The runtime could not confirm the answer"
    assert has_element?(view, "dialog input[type=radio][value='1'][checked]")

    {:ok, address} = OperatorDecision.address(updated)
    receipt = %{"answer" => "2", "source" => "paired Telegram operator", "recorded_at" => @revision}

    winner =
      Map.merge(saved_operation(), %{
        "id" => operation,
        "address" => address,
        "decision" => decision("Choose the confirmed checkpoint"),
        "receipt" => receipt,
        "completed" => ["receipt"]
      })

    :sys.replace_state(Boundary, fn state ->
      replies = %{reservation: {:error, :decision_busy}, decision_operation_get: {:ok, winner}}
      %{state | replies: replies}
    end)

    view |> form(".factory-request-answer", %{"answer" => "1"}) |> render_submit()
    assert_receive {:decision_reservation, :acquire, @issue_id, ^operation}
    assert_receive {:runtime_action, :decision_operation_get, %{"id" => ^operation}}
    render_async(view)
    assert has_element?(view, "dialog [data-receipt]", "Paired Telegram")
    assert has_element?(view, "dialog [data-receipt]", "2. Ask for a fresh checkpoint")
    refute has_element?(view, "dialog .factory-request-answer")
    assert has_element?(view, ".runtime-strip", "Intake enabled")
  end

  test "observation updates coalesce and the normal refresh tick reads the current scoped board", %{root: root} do
    start_dashboard(root, item: issue(root))
    {:ok, view, _html} = live(build_conn(), "/factory/board?issue=#{@issue_id}")
    assert has_element?(view, ".issue-title", "Original revision")
    :sys.replace_state(OperatorBoard, &put_in(&1.snapshot.issues, [Map.put(issue(root), :title, "Updated revision")]))

    send(view.pid, :observability_updated)
    send(view.pid, :observability_updated)
    refresh(view)
    assert has_element?(view, ".issue-title", "Updated revision")

    :sys.replace_state(OperatorBoard, &put_in(&1.snapshot.issues, []))
    for _ <- 1..5, do: send(view.pid, :runtime_tick)
    assert render(view) =~ "This issue is unavailable in this project."
    refute has_element?(view, "dialog")
  end

  test "an idle profile exposes frozen declared roles and generic blocked sessions stay scoped to their own issue", %{root: root} do
    workflow = Path.expand("../workflows/WORKFLOW.md")
    assert {:ok, %{config: %{"workflow_reporting" => reporting}}} = Workflow.load(workflow)
    pin_settings(&%{&1 | workflow_reporting: reporting})
    item = issue(root)
    start_dashboard(root, item: item)

    {:ok, view, _html} = live(build_conn(), "/factory/agents")
    assert has_element?(view, ".agent-card-defined", "Planner")
    assert has_element?(view, ".agent-card-defined", "No activity reported")
    refute has_element?(view, "[aria-label='Session agents']")

    blocker = Map.merge(active_run(item), %{blocked_at: @current, error: "Codex requires operator input"})
    :sys.replace_state(Boundary, &put_in(&1.snapshot.blocked, [blocker]))
    render_patch(view, "/factory")
    refresh(view)
    assert has_element?(view, "#factory-run option[selected]", "#{@issue_id} · Waiting for input")
    assert has_element?(view, ".issue-line", "Waiting for input")
    assert has_element?(view, ".request-strip", "Runtime waiting for input or approval")

    render_click(view, "open_request", %{"id" => "unknown-request"})
    refute has_element?(view, "dialog")

    render_patch(view, "/factory?session=retained-run-without-issue")
    assert has_element?(view, ".notice", "This session is no longer available.")
    refute has_element?(view, ".request-strip")
  end

  defp setup_project(root) do
    %{"id" => "workflow-fixture", "name" => "Workflow fixture", "repository" => root, "repository_key" => "fixture", "intake_settings" => ".ai/workflow.json", "setup_required" => true}
  end

  defp git_setup_project(root) do
    repository = Path.join(root, "product")
    origin = Path.join(root, "origin.git")
    File.mkdir_p!(repository)
    File.write!(Path.join(repository, ".gitignore"), "/.ai/work/\n/.ai/worktrees/\n")
    git!(repository, ["init", "-q", "-b", "main"])
    git!(repository, ["remote", "add", "origin", origin])
    git!(repository, ["add", ".gitignore"])
    git!(repository, ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "-qm", "Seed product"])
    git!(repository, ["update-ref", "refs/remotes/origin/main", "HEAD"])

    Map.merge(setup_project(repository), %{
      "origin" => origin,
      "base_branch" => "main",
      "guidance" => [],
      "state_root" => Path.join(root, "state"),
      "tracker_endpoint" => "http://127.0.0.1:1/graphql",
      "helper" => Path.expand("../../../scripts/symphony_workspace.py", __DIR__)
    })
  end

  defp git!(repository, args) do
    assert {_, 0} = System.cmd("git", ["-C", repository | args], stderr_to_stdout: true)
  end

  defp start_dashboard(root, opts \\ []) do
    runtime = %{
      test: self(),
      snapshot: Keyword.get_lazy(opts, :snapshot, &snapshot/0),
      requests: {:ok, %{requests: Keyword.get(opts, :requests, %{})}},
      operations: Keyword.get(opts, :operations, []),
      replies: Keyword.get(opts, :replies, %{})
    }

    items = Keyword.get_values(opts, :item)
    board = %{test: self(), snapshot: board_snapshot(items), requeue: nil, verify: opts[:verify]}
    start_supervised!(Supervisor.child_spec({Boundary, {Boundary, runtime}}, id: :operator_runtime_boundary))
    start_supervised!(Supervisor.child_spec({Boundary, {OperatorBoard, board}}, id: :operator_board_boundary))
    history = start_supervised!({RunHistory, name: ControlsHistory, path: Path.join(root, "controls-history")})

    config =
      :symphony_elixir
      |> Application.get_env(Endpoint, [])
      |> Keyword.merge(
        server: false,
        secret_key_base: String.duplicate("c", 64),
        orchestrator: Boundary,
        run_history: history,
        operator_controls_enabled: Keyword.get(opts, :controls, true)
      )

    Application.put_env(:symphony_elixir, Endpoint, config)
    start_supervised!(Endpoint)
  end

  defp start_paired_bot(root) do
    path = Path.join(root, "paired-test-telegram.json")
    credentials = %{"token" => "123456789:symphony-fixture-local-bot", "username" => "controls_fixture_bot", "chat_id" => 7, "user_id" => 7}
    :ok = OperatorState.save(path, credentials)
    reply = start_supervised!({Agent, fn -> {:ok, %{"message_id" => 12}} end})
    parent = self()

    request = fn _token, method, fields ->
      case method do
        "getUpdates" ->
          {:ok, []}

        "sendMessage" ->
          send(parent, {:telegram_send, fields})
          Agent.get(reply, & &1)

        _ ->
          {:ok, %{}}
      end
    end

    start_supervised!({OperatorTelegram, credentials_path: path, request: request})
    reply
  end

  defp snapshot do
    scope = OperatorScope.observation_id()

    %{
      scope_id: scope,
      diagnostic_scope: scope,
      running: [],
      blocked: [],
      retrying: [],
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      operator: %{paused: false, holds: %{}, error: nil, instructions: %{}},
      rate_limits: nil,
      queue_review: nil
    }
  end

  defp idle_paused_snapshot, do: put_in(snapshot(), [:operator, :paused], true)

  defp board_snapshot(items) do
    %{scope_id: OperatorScope.observation_id(), issues: items, updated_at: @revision, error: nil, refreshing: false}
  end

  defp replace_scope(items) do
    :sys.replace_state(Boundary, &%{&1 | snapshot: idle_paused_snapshot()})
    :sys.replace_state(OperatorBoard, &%{&1 | snapshot: board_snapshot(items)})
  end

  defp issue(root) do
    %{
      id: @issue_id,
      identifier: @issue_id,
      title: "Original revision",
      state: "Backlog",
      state_type: "backlog",
      url: nil,
      priority: 2,
      milestone: nil,
      dependencies: [],
      dependencies_incomplete: false,
      revision: @revision,
      workpad: "## Symphony Workpad\nStage: Review",
      workpad_id: "workpad-1",
      workpad_updated_at: @revision,
      stage: "Review",
      attention: false,
      comments_incomplete: false,
      blocker: nil,
      host_receipt_required: false,
      next_action: "Review the checkout evidence",
      workspace: root,
      artifacts: [],
      verification: nil,
      decision: nil
    }
  end

  defp active_run(item) do
    %{
      scope_id: OperatorScope.observation_id(),
      issue_id: item.id,
      identifier: item.identifier,
      state: "In Progress",
      session_id: "session-current",
      turn_count: 1,
      last_codex_event: :notification,
      last_codex_message: "Working",
      last_codex_timestamp: @current,
      codex_input_tokens: 4,
      codex_output_tokens: 8,
      codex_total_tokens: 12,
      started_at: @current,
      attempt_id: @attempt
    }
  end

  defp native_request do
    %{
      kind: :written,
      status: :held,
      delivery: :held,
      request_id: "owner-ask",
      revision: "revision-stable",
      issue_id: @issue_id,
      identifier: @issue_id,
      question: "How should the next run resume?",
      options: [],
      recommended: nil,
      attempt_id: @attempt,
      source_attempt_id: @attempt,
      address: %{"issue_id" => @issue_id, "revision" => "revision-stable", "hold_id" => "hold-lab"},
      receipt: nil,
      hold_id: "hold-lab",
      queue_allowed: false,
      answer_allowed: true
    }
  end

  defp native_receipt(answer), do: %{id: "receipt-bound", answer: answer, source: "telegram", recorded_at: @revision}

  defp put_requests(requests), do: :sys.replace_state(Boundary, &%{&1 | requests: {:ok, %{requests: requests}}})

  defp saved_operation do
    %{
      "id" => @legacy_operation,
      "item" => %{"id" => @issue_id, "identifier" => @issue_id, "workpad_updated_at" => @revision},
      "address" => %{"issue_id" => @issue_id, "workpad_revision" => @revision},
      "decision" => decision("Check the original decision"),
      "receipt_id" => "receipt-uncertain",
      "completed" => [],
      "conflict" => false
    }
  end

  defp decision_issue(root) do
    body = "Decision status: waiting for owner\n\n```symphony-decision\n#{Jason.encode!(decision("Choose the confirmed checkpoint"))}\n```\n"
    {:ok, parsed} = OperatorDecision.parse(body)
    %{issue(root) | workpad: body, decision: parsed}
  end

  defp decision(question) do
    %{
      "id" => "confirm-checkpoint",
      "question" => question,
      "options" => [
        %{"id" => "1", "label" => "Use the saved checkpoint", "description" => "Continue after confirming the saved verification."},
        %{"id" => "2", "label" => "Ask for a fresh checkpoint", "description" => "Keep the issue held for another review."}
      ],
      "recommended" => "1"
    }
  end

  defp raw_tracker(root, project \\ "controls-raw") do
    opts = [workspace_root: root, tracker_endpoint: "http://127.0.0.1:1/graphql", tracker_project_slug: project]
    write_workflow_file!(Workflow.workflow_file_path(), opts)
    {:ok, %{id: scope}} = OperatorScope.current()
    scope
  end

  defp pin_profile(profile) do
    pin_settings(&%{&1 | project: profile})
  end

  defp pin_settings(update) do
    previous = :sys.get_state(WorkflowStore)
    on_exit(fn -> :sys.replace_state(WorkflowStore, fn _ -> previous end) end)
    :sys.replace_state(WorkflowStore, &update_in(&1.settings, update))
  end

  defp refresh(view) do
    send(view.pid, :runtime_refresh)
    render(view)
  end
end
