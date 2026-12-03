defmodule SymphonyElixirWeb.OperatorPanelTest do
  use SymphonyElixir.TestSupport
  use Phoenix.Component

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phoenix.Component
  alias SymphonyElixir.{OperatorBoard, OperatorScope, OperatorTelegram, PathSafety, RunHistory}
  alias SymphonyElixirWeb.{Endpoint, OperatorPanel}

  @endpoint Endpoint
  @updated "2026-11-18T12:00:00Z"
  @hold %{"reason" => "awaiting_review", "held_at" => @updated}

  # The board re-reads Linear before returning the result of a review. Control
  # that response here so the component can cover each operator-visible outcome.
  defmodule BoardReplies do
    use GenServer

    def start_link({name, replies}), do: GenServer.start_link(__MODULE__, replies, name: name)
    def start_link(replies), do: start_link({OperatorBoard, replies})
    def init(replies), do: {:ok, replies}

    def handle_call(request, _from, [reply | rest]), do: {:reply, reply.(request), rest}
  end

  setup context do
    {:ok, root} = PathSafety.canonicalize(Path.dirname(Workflow.workflow_file_path()))
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: root, tracker_kind: "memory")
    original = Application.fetch_env!(:symphony_elixir, Endpoint)
    on_exit(fn -> Application.put_env(:symphony_elixir, Endpoint, original) end)

    options =
      Keyword.merge(original,
        server: false,
        secret_key_base: String.duplicate("s", 64),
        operator_controls_enabled: Map.get(context, :controls, false),
        orchestrator: Map.get(context, :runtime, Orchestrator)
      )

    Application.put_env(:symphony_elixir, Endpoint, options)
    start_supervised!({Endpoint, []})
    %{root: root}
  end

  @tag controls: true
  test "the catalogue board opens the issue in its own lane and closes it" do
    {:ok, view, _} = live(build_conn(), "/legacy/design-system")
    view |> element("button[phx-value-filter=board]") |> render_click()
    assert has_element?(view, ~s(section[aria-label=Backlog] h3), "Backlog")
    view |> element(~s(section[aria-label=Todo] button[phx-value-id=INV-102])) |> render_click()
    assert has_element?(view, "dialog h3", "long item name")
    view |> element("button[data-drawer-close]") |> render_click()
    refute has_element?(view, "dialog")
  end

  @tag controls: true, runtime: __MODULE__.OnlySelectedAttempt
  test "exact-attempt stop distinguishes an unconfirmed action from a verified stop", %{runtime: runtime} do
    matching_stop = {:operator_control, :stop, %{"id" => "INV-1", "attempt_id" => "active-attempt"}}
    preserved = fn ^matching_stop -> {:error, :operator_call_unconfirmed} end
    stopped = fn ^matching_stop -> {:ok, %{paused: true}} end
    start_supervised!({BoardReplies, {runtime, [preserved, stopped]}})

    params = %{"id" => "INV-1", "attempt" => "active-attempt"}
    socket = panel([issue()])
    assert notice(event(socket, "stop_attempt", params)) =~ "could not confirm"
    assert notice(event(socket, "stop_attempt", params)) =~ "Run stopped"
  end

  @tag controls: true
  test "legacy review actions distinguish unconfirmed provider effects and definite refusal" do
    item = issue()

    actions = [
      fn {:verify, _, _, :browser, nil} -> {:error, :operator_call_unconfirmed} end,
      fn {:resume_target, _, _, _, {:interactive, nil}} -> {:error, :resume_unconfirmed} end,
      fn {:resume_target, _, _, _, {:interactive, nil}} -> {:error, :stale_review} end,
      fn {:requeue_review, _, _, _, _} -> {:error, :operator_call_unconfirmed} end
    ]

    start_supervised!({BoardReplies, actions})
    socket = panel([item])
    resume = %{"id" => item.id, "note" => "Verified the checkpoint", "resolved" => "true"}
    requeue = Map.merge(resume, %{"held_at" => @updated, "revision" => item.revision})

    assert notice(event(socket, "verify", %{"id" => item.id})) =~ "could not confirm"
    assert notice(event(socket, "resume", %{"resume" => resume})) =~ "could not confirm"
    assert notice(event(socket, "resume", %{"resume" => resume})) =~ "Resume was refused"
    assert notice(event(socket, "requeue_review", %{"resume" => requeue})) =~ "could not confirm"
  end

  test "attention, board refresh, empty project, and empty search have distinct messages" do
    socket = panel([])
    assert element_text(socket, ".queue-empty") =~ "No issues need attention"
    assert element_text(panel([], board: %{updated_at: nil}), ".queue-empty") == "Loading issues…"
    assert element_text(panel([], board: %{error: "Refresh failed"}), ".queue-empty") == "No saved issues are available."
    all = event(socket, "filter", %{"filter" => "all"})
    assert element_text(all, ".queue-empty") == "No issues in the project."
    assert element_text(event(all, "search", %{"search" => "discount"}), ".queue-empty") == "No issues match your search."
  end

  test "milestones, priority labels and incomplete dependencies remain visible in issue details" do
    milestone = %{id: "release", name: "Opening day", sort_order: 1, target_date: "2026-12-01"}

    dependencies = [
      %{identifier: "INV-2", url: "https://linear.app/test/issue/INV-2", state: "Done"},
      %{identifier: "INV-3", url: nil, state: nil}
    ]

    metadata = %{milestone: milestone, dependencies: dependencies, dependencies_incomplete: true}

    issues =
      for priority <- 1..5 do
        Map.merge(%{issue("INV-#{priority}") | priority: priority}, metadata)
      end

    socket = panel(issues)
    assert attribute(socket, ".milestone-list progress", "aria-label") == ["Opening day: 0 of 5 assigned issues done"]
    assert element_text(socket, ".milestone-list") =~ "Target 2026-12-01"

    for {issue, label} <- Enum.zip(issues, ~w(Urgent High Normal Low No)) do
      assert element_text(socket, ~s(.issue-row[phx-value-id="#{issue.id}"])) =~ label <> " priority"
    end

    assert attribute(socket, ".dependency-list a", "href") == ["https://linear.app/test/issue/INV-2"]
    assert element_text(socket, ".dependency-list") =~ "Unknown"
    assert element_text(socket, ".dependency-list") =~ "INV-3"
    assert element_text(socket, "#issue-dependencies-INV-1") =~ "More dependencies exist"
  end

  test "the backlog review shows the current outcome, selected issue and next review time" do
    for {status, label} <- [{"promoted", "Ready issue selected"}, {"discarded", "Review expired"}, {"cooldown", "Waiting"}, {"idle", "Idle"}] do
      review = %{status: status, message: "Latest review", selected: "INV-1", next_review_at: @updated}
      socket = panel([], payload: %{queue_review: review})
      assert element_text(socket, "#backlog-review-details .badge") == label
      assert element_text(socket, "#backlog-review-details") =~ "Selected INV-1"
      assert attribute(socket, "#queue-review-next", "datetime") == [@updated]
    end
  end

  test "saved files can be opened from the issue that owns them", %{root: root} do
    workspace = Path.join(root, "INV-1")
    folder = Path.join(workspace, ".ai/work/issue")
    File.mkdir_p!(folder)
    {_, 0} = System.cmd("git", ["-C", workspace, "init", "--quiet"])
    File.write!(Path.join(folder, "plan.md"), "Verify a completed payment.")
    File.write!(Path.join(workspace, "checkout.txt"), "local implementation")
    note = "## Symphony Workpad\n- Registered artifact folder: #{folder}"
    item = issue("INV-1", note)
    socket = panel([item])
    assert element_text(socket, "#issue-artifacts-INV-1") =~ "Registered artifacts (1)"
    assert attribute(socket, "#workpad-time-INV-1", "datetime") == [@updated]
    opened = event(socket, "artifact", %{"name" => "plan.md"})
    assert element_text(opened, "#issue-artifacts-INV-1 pre") == "Verify a completed payment."
    assert element_text(event(socket, "changes"), "#issue-changes-INV-1 pre") =~ "checkout.txt"
    assert notice(event(socket, "artifact", %{"name" => "unregistered.md"})) =~ "unavailable or outside"
  end

  test "each blocked review control explains the reason and keeps the saved issue visible" do
    item = %{issue() | workspace: "/test/checkout"}
    run = live_run(item)

    scenarios = [
      {[operator: %{error: "unreadable"}], %{}, "Repair the operator state first."},
      {[board: %{error: "stale"}], %{}, "Refresh the Linear board first."},
      {[board: %{verifying: true}], %{}, "A host verification is running."},
      {[payload: %{running: [run]}], %{}, "Wait for this run to finish."},
      {[], %{comments_incomplete: true}, "Linear returned an incomplete workpad."},
      {[], %{state: "Done"}, "outside the project's active states"},
      {[], %{workspace: nil}, "no verified local workspace"}
    ]

    for {options, issue_changes, reason} <- scenarios do
      socket = held_panel(Map.merge(item, issue_changes), options)
      assert element_text(socket, "#return-help") =~ reason
      assert attribute(socket, ".return-form button", "disabled") != []
    end

    ready = held_panel(item, [])
    assert element_text(ready, ".return-form button") == "Queue another run"
    assert attribute(ready, ".return-form button", "disabled") == []
    assert attribute(ready, "input[name='resume[held_at]']", "value") == [@updated]
    assert attribute(ready, ".metric-icon--held", "aria-hidden") == ["true"]

    stopped = %{"reason" => "Stopped by operator", "stopped_at" => @updated}
    assert element_text(panel([item], operator: %{holds: %{item.id => stopped}}), ".decision-panel") =~ "workspace is available for recovery"
    without_workspace = panel([%{item | workspace: nil}], operator: %{holds: %{item.id => stopped}})
    stopped_message = element_text(without_workspace, ".decision-panel")
    assert stopped_message =~ "The run was stopped."
    refute stopped_message =~ "workspace is available for recovery"

    for {changes, reason} <- [{%{comments_incomplete: true}, "incomplete workpad"}, {%{workpad: ""}, "no saved workpad"}] do
      assert element_text(panel([Map.merge(item, changes)]), "#return-help") =~ reason
    end
  end

  test "the host check action displays a running check and the outcome of a saved receipt" do
    item = %{issue() | workspace: "/test/checkout", host_receipt_required: true}
    socket = panel([item])
    assert element_text(socket, ".decision-action button") == "Run E2E on this Mac"
    assert element_text(socket, "#host-check-reason") =~ "A current pass is required"
    running = panel([item], board: %{verifying: true, verifying_issue: item.id})
    assert element_text(running, ".decision-action button") == "Running E2E…"

    for {status, label} <- [{"failed", "Failed"}, {"stale", "Stale"}] do
      receipt = %{"status" => status, "finished_at" => nil, "output" => "Recorded check"}
      recorded = panel([%{item | verification: receipt}])
      assert element_text(recorded, ".receipt-line .badge") == label
      assert element_text(recorded, "#issue-verification-INV-1 pre") == "Recorded check"
    end

    original = :sys.get_state(WorkflowStore)
    on_exit(fn -> :sys.replace_state(WorkflowStore, fn _ -> original end) end)
    :sys.replace_state(WorkflowStore, &%{&1 | settings: %{&1.settings | project: %{"verification" => []}}})
    unavailable = panel([item])
    assert element_text(unavailable, ".receipt-line .badge") == "Unavailable"
    assert element_text(unavailable, "#host-check-reason") =~ "Add a host verification command"
    assert attribute(unavailable, ".decision-action button", "disabled") != []
  end

  test "a dashboard without control access rejects stale or unsolicited events" do
    socket = panel([issue()])
    assert notice(event(socket, "intake", %{"action" => "pause"})) =~ "could not be saved"
    assert notice(event(socket, "select", %{"id" => "missing"})) =~ "no longer on this board"
    assert notice(event(socket, "verify", %{"id" => "different"})) =~ "Select the current issue"
    assert notice(event(socket, "verify", %{"id" => "INV-1"})) =~ "Pause intake"
    assert notice(event(socket, "resume", %{"resume" => %{"id" => "INV-1"}})) =~ "Confirm the blocker"
    assert notice(event(socket, "requeue_review", %{"resume" => %{"id" => "INV-1"}})) =~ "Confirm that you reviewed"
    assert notice(event(socket, "telegram_setup", %{"telegram" => %{"token" => "invalid"}})) =~ "Telegram setup failed"
    assert notice(event(socket, "telegram_renew")) =~ "could not be renewed"
  end

  @tag controls: true
  test "review actions use the selected revision and show the board's intake and verification results" do
    item = issue()
    socket = panel([item])
    target = %{id: item.id, revision: item.revision, expected_scope: nil}

    start_supervised!(
      {BoardReplies,
       [
         fn {:continue_intake, Orchestrator} -> {:ok, %{paused: false}} end,
         fn {:verify, "INV-1", @updated, :browser, nil} -> :ok end,
         fn {:verify, "INV-1", @updated, :browser, nil} -> {:error, :host_verification_unconfigured} end,
         fn {:resume_target, "INV-1", @updated, "Fixed", {:interactive, nil}} -> :ok end,
         fn {:requeue_review, ^target, @updated, "Retry", _read} -> {:ok, %{paused: true}} end,
         fn {:requeue_review, ^target, @updated, "Retry", _read} -> {:ok, %{paused: false}} end,
         fn {:requeue_review, ^target, @updated, "Retry", _read} -> {:error, :review_hold_changed} end
       ]}
    )

    assert notice(event(socket, "intake", %{"action" => "continue_intake"})) =~ "Intake setting saved"
    assert notice(event(socket, "verify", %{"id" => item.id})) =~ "Host E2E verification started"
    assert notice(event(socket, "verify", %{"id" => item.id})) =~ "Add a host verification command"
    args = %{"id" => item.id, "resolved" => "true", "note" => "Fixed"}
    assert notice(event(socket, "resume", %{"resume" => args})) =~ "Issue returned to Todo"
    args = Map.merge(args, %{"revision" => item.revision, "held_at" => @updated, "note" => "Retry"})

    for message <- ["Another run is queued. Resume intake to let it start.", "Another run is queued.", "The run could not be queued."] do
      assert notice(event(socket, "requeue_review", %{"resume" => args})) =~ message
    end
  end

  test "the instruction form keeps the selected issue and reports an unsaved instruction" do
    socket = panel([issue()])
    params = %{"instruction" => %{"id" => "INV-1", "text" => "Recheck the receipt"}}
    assert notice(event(socket, "instruction", params)) =~ "Action could not be saved."
    assert element_text(socket, "#selected-issue-title") == "Test INV-1"
  end

  @tag controls: true
  test "legacy Telegram settings pass the verified dashboard scope to the local authority", %{root: root} do
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: root, tracker_kind: "linear")
    scope = OperatorScope.observation_id()
    assert is_binary(scope)
    snapshot = fn {:settings, ^scope, :snapshot} -> %{status: "not connected", pairing_url: nil, error: nil} end
    setup = fn {:settings, ^scope, {:setup, "local-fixture-token"}} -> :ok end
    renew = fn {:settings, ^scope, :renew_pairing} -> :ok end
    replies = [snapshot, setup, snapshot, renew, snapshot]
    authority = start_supervised!({BoardReplies, {OperatorTelegram, replies}})

    socket = panel([])
    setup_result = event(socket, "telegram_setup", %{"telegram" => %{"token" => "local-fixture-token"}})
    assert notice(setup_result) =~ "Bot validated"
    assert notice(event(setup_result, "telegram_renew")) =~ "New private pairing link generated"
    assert :sys.get_state(authority) == []
  end

  test "Telegram shows the setup, pairing, delivery errors and private reply status" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "linear")
    socket = panel([])
    disconnected = %{status: "not connected", pairing_url: nil, error: nil}
    pairing = %{disconnected | status: "waiting for private pairing", pairing_url: "https://t.me/fixture"}
    assert element_text(Component.assign(socket, :telegram, disconnected), "#telegram-settings summary") =~ "Setup needed"
    assert element_text(Component.assign(socket, :telegram, disconnected), "form[phx-submit=telegram_setup] button") == "Connect dedicated bot"
    pairing_socket = Component.assign(socket, :telegram, pairing)
    assert element_text(pairing_socket, "#telegram-settings summary") =~ "Pairing"
    assert attribute(pairing_socket, "#telegram-settings a", "href") == ["https://t.me/fixture"]
    assert element_text(Component.assign(socket, :telegram, %{pairing | error: "Connection lost"}), "#telegram-settings summary") =~ "Connection issue"

    for {status, label} <- [{"declined", "Declined"}, {"unknown", "No result yet"}] do
      telegram = Map.put(disconnected, :last_test, %{status: status, at: "unknown timestamp"})
      updated = Component.assign(socket, :telegram, telegram)
      assert element_text(updated, ".telegram-last-test strong") == label
      assert element_text(updated, "#telegram-test-time") == "unknown timestamp"
    end
  end

  test "history loads more than one storage page in order and reports the live run's latest activity", %{root: root} do
    history = start_supervised!({RunHistory, path: Path.join(root, "history")})
    item = %{issue() | attention: false}
    {:ok, run_id} = RunHistory.start_run(item, [], history)

    for index <- 1..215 do
      revision = DateTime.utc_now() |> DateTime.add(index, :second) |> DateTime.to_iso8601()
      :ok = RunHistory.checkpoint(item.identifier, revision, "Checkpoint #{index}", "Proceed", history)
    end

    socket =
      panel([item], payload: %{running: [live_run(item)]})
      |> event("filter", %{"filter" => "board"})
      |> event("select", %{"id" => item.id})

    assert element_text(socket, ".issue-row .badge") == "Running"
    assert element_text(socket, ".activity-panel") =~ "Checkpoint saved"
    assert attribute(socket, "#last-event-time-INV-1", "datetime") == [@updated]
    older = Enum.reduce(1..4, socket, fn _, previous -> event(previous, "history_older") end)
    assert Enum.count(Floki.find(document(older), ".history-timeline li")) == 216
    assert hd(older.assigns.history_events).text =~ "Checkpoint 215"
    assert List.last(older.assigns.history_events).title == "Run started"

    :ok = RunHistory.finish(run_id, :failed, history)
    {:ok, interrupted} = RunHistory.start_run(item, [], history)
    :ok = RunHistory.finish(interrupted, :interrupted, history)
    refreshed = panel([%{item | attention: true}])
    assert element_text(refreshed, ".history-controls") =~ "Failed"
    assert element_text(refreshed, ".history-controls") =~ "Interrupted"
  end

  test "a history status without a display label retains its recorded value" do
    socket = panel([issue()])
    session = %{id: "previous-run", status: "cancelled", started_at: @updated}
    restored = Component.assign(socket, :history_sessions, [session])
    assert element_text(restored, "option[value=previous-run]") =~ "cancelled"
  end

  defp issue(id \\ "INV-1", note \\ "## Symphony Workpad\n- Stage: Decision needed") do
    raw = %{
      "id" => id,
      "identifier" => id,
      "title" => "Test #{id}",
      "updatedAt" => @updated,
      "state" => %{"name" => "Todo", "type" => "unstarted"},
      "comments" => %{"nodes" => [%{"id" => "workpad", "body" => note, "updatedAt" => @updated}], "pageInfo" => %{"hasNextPage" => false}}
    }

    %{OperatorBoard.work_item(raw) | attention: true}
  end

  defp live_run(item), do: %{issue_id: item.id, issue_identifier: item.identifier, started_at: @updated, last_event_at: @updated, last_message: "Starting"}

  defp held_panel(item, opts) do
    opts = Keyword.update(opts, :operator, %{holds: %{item.id => @hold}}, &Map.put(&1, :holds, %{item.id => @hold}))
    panel([item], Keyword.put(opts, :project_profile, true))
  end

  defp panel(issues, opts \\ []) do
    base = %{holds: %{}, instructions: %{}, paused: true, error: nil}
    operator = Map.merge(base, Keyword.get(opts, :operator, %{}))
    payload = Map.merge(%{operator: operator, running: [], counts: %{running: 0, retrying: 0}}, Keyword.get(opts, :payload, %{}))
    board = Map.merge(%{issues: issues, updated_at: @updated, error: nil, refreshing: false}, Keyword.get(opts, :board, %{}))

    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, myself: %Phoenix.LiveComponent.CID{cid: 1}},
      private: %{live_temp: %{}, lifecycle: %Phoenix.LiveView.Lifecycle{}}
    }

    {:ok, socket} = OperatorPanel.mount(socket)

    {:ok, socket} =
      OperatorPanel.update(
        %{payload: payload, board: board, project_profile: Keyword.get(opts, :project_profile, false)},
        socket
      )

    socket
  end

  defp event(socket, action, params \\ %{}) do
    {:noreply, updated} = OperatorPanel.handle_event(action, params, socket)
    updated
  end

  defp document(%{assigns: assigns}) do
    ~H"<OperatorPanel.render {assigns} />"
    |> rendered_to_string()
    |> Floki.parse_fragment!()
  end

  defp element_text(socket, selector), do: socket |> document() |> Floki.find(selector) |> Floki.text(sep: " ") |> String.trim()
  defp attribute(socket, selector, name), do: socket |> document() |> Floki.find(selector) |> Floki.attribute(name)
  defp notice(socket), do: element_text(socket, "p.notice[role=status]")
end
