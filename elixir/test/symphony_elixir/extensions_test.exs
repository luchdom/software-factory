# Modified for Software Factory.

defmodule SymphonyElixir.ExtensionsTest do
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias SymphonyElixir.Linear.Adapter
  alias SymphonyElixir.OperatorBoard
  alias SymphonyElixir.OperatorState
  alias SymphonyElixir.OperatorTelegram
  alias SymphonyElixir.Tracker.Memory

  @endpoint SymphonyElixirWeb.Endpoint

  defmodule FakeLinearClient do
    def fetch_issues_by_states(states) do
      send(self(), {:fetch_issues_by_states_called, states})
      {:ok, states}
    end

    def fetch_issues_by_ids(issue_ids) do
      send(self(), {:fetch_issues_by_ids_called, issue_ids})
      {:ok, issue_ids}
    end
  end

  defmodule SlowOrchestrator do
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, :ok, opts)
    end

    def init(:ok), do: {:ok, :ok}

    def handle_call(:snapshot, _from, state) do
      Process.sleep(25)
      {:reply, %{}, state}
    end

    def handle_call(:request_refresh, _from, state) do
      {:reply, :unavailable, state}
    end
  end

  defmodule StaticOrchestrator do
    use GenServer

    def start_link(opts) do
      name = Keyword.fetch!(opts, :name)
      GenServer.start_link(__MODULE__, opts, name: name)
    end

    def init(opts), do: {:ok, opts}

    def handle_call(:snapshot, _from, state) do
      {:reply, Keyword.fetch!(state, :snapshot), state}
    end

    def handle_call(:request_refresh, _from, state) do
      {:reply, Keyword.get(state, :refresh, :unavailable), state}
    end

    def handle_call({:operator_control, :stop, params}, _from, state) do
      send(Keyword.fetch!(state, :recipient), {:stop_clicked, params})
      {:reply, {:ok, %{}}, state}
    end
  end

  setup do
    linear_client_module = Application.get_env(:symphony_elixir, :linear_client_module)

    on_exit(fn ->
      if is_nil(linear_client_module) do
        Application.delete_env(:symphony_elixir, :linear_client_module)
      else
        Application.put_env(:symphony_elixir, :linear_client_module, linear_client_module)
      end
    end)

    :ok
  end

  setup do
    endpoint_config = Application.get_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, [])

    on_exit(fn ->
      Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    end)

    :ok
  end

  test "workflow store reloads changes, keeps last good workflow, and falls back when stopped" do
    ensure_workflow_store_running()
    assert {:ok, %{prompt: "You are an agent for this repository."}} = Workflow.current()

    write_workflow_file!(Workflow.workflow_file_path(),
      prompt: "Second prompt",
      poll_interval_ms: 45_000
    )

    send(WorkflowStore, :poll)

    assert_eventually(fn ->
      match?({:ok, %{prompt: "Second prompt"}}, Workflow.current())
    end)

    good_settings = Config.settings!()
    assert good_settings.polling.interval_ms == 45_000

    File.write!(Workflow.workflow_file_path(), "---\ntracker: [\n---\nBroken prompt\n")
    assert {:error, _reason} = WorkflowStore.force_reload()
    assert {:ok, %{prompt: "Second prompt"}} = Workflow.current()

    File.write!(
      Workflow.workflow_file_path(),
      "---\npolling:\n  interval_ms: nope\n---\nTyped-invalid prompt\n"
    )

    assert {:error, {:invalid_workflow_config, message}} = WorkflowStore.force_reload()
    assert message =~ "polling.interval_ms"
    assert {:ok, %{prompt: "Second prompt"}} = Workflow.current()
    assert Config.settings!().polling.interval_ms == good_settings.polling.interval_ms
    assert {:error, {:invalid_workflow_config, _message}} = Config.validate!()

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_kind: "linear",
      tracker_api_token: "token",
      tracker_project_slug: nil,
      prompt: "Semantic-invalid prompt"
    )

    assert {:error, :missing_linear_project_slug} = WorkflowStore.force_reload()
    assert {:ok, %{prompt: "Second prompt"}} = Workflow.current()
    assert Config.settings!().polling.interval_ms == good_settings.polling.interval_ms
    assert {:error, :missing_linear_project_slug} = Config.validate!()

    third_workflow = Path.join(Path.dirname(Workflow.workflow_file_path()), "THIRD_WORKFLOW.md")
    write_workflow_file!(third_workflow, prompt: "Third prompt")
    Workflow.set_workflow_file_path(third_workflow)
    assert {:ok, %{prompt: "Third prompt"}} = Workflow.current()

    assert :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, WorkflowStore)
    assert {:ok, %{prompt: "Third prompt"}} = WorkflowStore.current()
    assert {:ok, settings} = WorkflowStore.settings()
    assert settings.polling.interval_ms == 30_000
    assert :ok = WorkflowStore.force_reload()
    assert {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, WorkflowStore)
  end

  test "workflow store init stops on missing workflow file" do
    missing_path = Path.join(Path.dirname(Workflow.workflow_file_path()), "MISSING_WORKFLOW.md")
    Workflow.set_workflow_file_path(missing_path)

    assert {:stop, {:missing_workflow_file, ^missing_path, :enoent}} = WorkflowStore.init([])
    assert :unavailable = WorkflowStore.launch_root()
  end

  test "workflow store start_link and poll callback cover missing-file error paths" do
    ensure_workflow_store_running()
    existing_path = Workflow.workflow_file_path()
    manual_path = Path.join(Path.dirname(existing_path), "MANUAL_WORKFLOW.md")
    missing_path = Path.join(Path.dirname(existing_path), "MANUAL_MISSING_WORKFLOW.md")

    assert :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, WorkflowStore)

    Workflow.set_workflow_file_path(missing_path)

    assert {:error, {:missing_workflow_file, ^missing_path, :enoent}} =
             WorkflowStore.settings()

    assert {:error, {:missing_workflow_file, ^missing_path, :enoent}} =
             WorkflowStore.force_reload()

    write_workflow_file!(manual_path, prompt: "Manual workflow prompt")
    Workflow.set_workflow_file_path(manual_path)

    assert {:ok, manual_pid} = WorkflowStore.start_link()
    assert Process.alive?(manual_pid)

    state = :sys.get_state(manual_pid)
    File.write!(manual_path, "---\ntracker: [\n---\nBroken prompt\n")
    assert {:noreply, returned_state} = WorkflowStore.handle_info(:poll, state)
    assert returned_state.workflow.prompt == "Manual workflow prompt"
    refute returned_state.stamp == nil
    assert_receive :poll, 1_100

    Workflow.set_workflow_file_path(missing_path)
    assert {:noreply, path_error_state} = WorkflowStore.handle_info(:poll, returned_state)
    assert path_error_state.workflow.prompt == "Manual workflow prompt"
    assert_receive :poll, 1_100

    Workflow.set_workflow_file_path(manual_path)
    File.rm!(manual_path)
    assert {:noreply, removed_state} = WorkflowStore.handle_info(:poll, path_error_state)
    assert removed_state.workflow.prompt == "Manual workflow prompt"
    assert_receive :poll, 1_100

    assert :ok = GenServer.stop(manual_pid)

    Workflow.set_workflow_file_path(existing_path)

    restart_result = Supervisor.restart_child(SymphonyElixir.Supervisor, WorkflowStore)

    assert match?({:ok, _pid}, restart_result) or
             match?({:error, {:already_started, _pid}}, restart_result)

    assert :ok = WorkflowStore.force_reload()
  end

  test "tracker delegates to memory and linear adapters" do
    issue = %Issue{id: "issue-1", identifier: "MT-1", state: "In Progress"}
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue, %{id: "ignored"}])
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory")

    assert Config.settings!().tracker.kind == "memory"
    assert SymphonyElixir.Tracker.adapter() == Memory
    assert {:ok, [^issue]} = SymphonyElixir.Tracker.fetch_issues_by_states([" in progress ", 42])
    assert {:ok, [^issue]} = SymphonyElixir.Tracker.fetch_issues_by_ids(["issue-1"])

    binding = SymphonyElixir.Tracker.bind_agent_tools()
    assert binding.adapter == Memory
    assert binding.tool_specs == []
    assert binding.secret_environment_names == []

    assert SymphonyElixir.Tracker.execute_bound_agent_tool(binding, "not_a_memory_tool", %{})[
             "success"
           ] == false

    assert {:error, {:unsupported_tracker_kind, "future-tracker"}} =
             SymphonyElixir.Tracker.adapter_for_kind("future-tracker")

    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "linear")
    assert SymphonyElixir.Tracker.adapter() == Adapter
    assert SymphonyElixir.Tracker.bind_agent_tools().secret_environment_names == ["LINEAR_API_KEY"]
  end

  test "linear adapter delegates reads and advertises its native agent tool" do
    Application.put_env(:symphony_elixir, :linear_client_module, FakeLinearClient)

    assert {:ok, ["Todo"]} = Adapter.fetch_issues_by_states(["Todo"])
    assert_receive {:fetch_issues_by_states_called, ["Todo"]}

    assert {:ok, ["issue-1"]} = Adapter.fetch_issues_by_ids(["issue-1"])
    assert_receive {:fetch_issues_by_ids_called, ["issue-1"]}

    assert [%{"name" => "linear_graphql"}] = Adapter.agent_tool_specs()
  end

  test "phoenix observability api preserves state, issue, and refresh responses" do
    snapshot = static_snapshot()
    orchestrator_name = Module.concat(__MODULE__, :ObservabilityApiOrchestrator)

    {:ok, _pid} =
      StaticOrchestrator.start_link(
        name: orchestrator_name,
        snapshot: snapshot,
        refresh: %{
          queued: true,
          coalesced: false,
          requested_at: DateTime.utc_now(),
          operations: ["poll", "reconcile"]
        }
      )

    start_test_endpoint(orchestrator: orchestrator_name, snapshot_timeout_ms: 50)

    conn = get(build_conn(), "/api/v1/state")
    state_payload = json_response(conn, 200)

    assert state_payload == %{
             "generated_at" => state_payload["generated_at"],
             "counts" => %{"running" => 1, "retrying" => 1, "blocked" => 1},
             "running" => [
               %{
                 "issue_id" => "issue-http",
                 "issue_identifier" => "MT-HTTP",
                 "issue_url" => "https://example.org/issues/MT-HTTP",
                 "state" => "In Progress",
                 "worker_host" => nil,
                 "workspace_path" => nil,
                 "session_id" => "thread-http",
                 "turn_count" => 7,
                 "last_event" => "notification",
                 "last_message" => "rendered",
                 "started_at" => snapshot.running |> hd() |> Map.fetch!(:started_at) |> DateTime.to_iso8601(),
                 "last_event_at" => nil,
                 "tokens" => %{"input_tokens" => 4, "output_tokens" => 8, "total_tokens" => 12}
               }
             ],
             "retrying" => [
               %{
                 "issue_id" => "issue-retry",
                 "issue_identifier" => "MT-RETRY",
                 "issue_url" => "https://example.org/issues/MT-RETRY",
                 "attempt" => 2,
                 "due_at" => state_payload["retrying"] |> List.first() |> Map.fetch!("due_at"),
                 "error" => "boom",
                 "worker_host" => nil,
                 "workspace_path" => nil
               }
             ],
             "blocked" => [
               %{
                 "issue_id" => "issue-blocked",
                 "issue_identifier" => "MT-BLOCKED",
                 "issue_url" => "https://example.org/issues/MT-BLOCKED",
                 "state" => "In Progress",
                 "error" => "codex turn requires operator input",
                 "worker_host" => "dm-dev2",
                 "workspace_path" => "/workspaces/MT-BLOCKED",
                 "session_id" => "thread-blocked",
                 "blocked_at" => state_payload["blocked"] |> List.first() |> Map.fetch!("blocked_at"),
                 "last_event" => "turn_input_required",
                 "last_message" => "turn blocked: waiting for user input",
                 "last_event_at" => state_payload["blocked"] |> List.first() |> Map.fetch!("last_event_at")
               }
             ],
             "codex_totals" => %{
               "input_tokens" => 4,
               "output_tokens" => 8,
               "total_tokens" => 12,
               "seconds_running" => 42.5
             },
             "rate_limits" => %{"primary" => %{"remaining" => 11}}
           }

    conn = get(build_conn(), "/api/v1/MT-HTTP")
    issue_payload = json_response(conn, 200)

    assert issue_payload == %{
             "issue_identifier" => "MT-HTTP",
             "issue_id" => "issue-http",
             "status" => "running",
             "workspace" => %{
               "path" => Path.join(Config.settings!().workspace.root, "MT-HTTP"),
               "host" => nil
             },
             "attempts" => %{"restart_count" => 0, "current_retry_attempt" => 0},
             "running" => %{
               "worker_host" => nil,
               "workspace_path" => nil,
               "session_id" => "thread-http",
               "turn_count" => 7,
               "state" => "In Progress",
               "started_at" => snapshot.running |> hd() |> Map.fetch!(:started_at) |> DateTime.to_iso8601(),
               "last_event" => "notification",
               "last_message" => "rendered",
               "last_event_at" => nil,
               "tokens" => %{"input_tokens" => 4, "output_tokens" => 8, "total_tokens" => 12}
             },
             "retry" => nil,
             "blocked" => nil,
             "logs" => %{"codex_session_logs" => []},
             "recent_events" => [],
             "last_error" => nil,
             "tracked" => %{}
           }

    conn = get(build_conn(), "/api/v1/MT-RETRY")

    assert %{"status" => "retrying", "retry" => %{"attempt" => 2, "error" => "boom"}} =
             json_response(conn, 200)

    conn = get(build_conn(), "/api/v1/MT-BLOCKED")

    assert %{
             "status" => "blocked",
             "last_error" => "codex turn requires operator input",
             "blocked" => %{
               "session_id" => "thread-blocked",
               "state" => "In Progress",
               "error" => "codex turn requires operator input"
             }
           } = json_response(conn, 200)

    conn = get(build_conn(), "/api/v1/MT-MISSING")

    assert json_response(conn, 404) == %{
             "error" => %{"code" => "issue_not_found", "message" => "Issue not found"}
           }

    conn = post(build_conn(), "/api/v1/refresh", %{})

    assert %{"queued" => true, "coalesced" => false, "operations" => ["poll", "reconcile"]} =
             json_response(conn, 202)
  end

  test "phoenix observability api preserves 405, 404, and unavailable behavior" do
    unavailable_orchestrator = Module.concat(__MODULE__, :UnavailableOrchestrator)
    start_test_endpoint(orchestrator: unavailable_orchestrator, snapshot_timeout_ms: 5)

    assert json_response(post(build_conn(), "/api/v1/state", %{}), 405) ==
             %{"error" => %{"code" => "method_not_allowed", "message" => "Method not allowed"}}

    assert json_response(get(build_conn(), "/api/v1/refresh"), 405) ==
             %{"error" => %{"code" => "method_not_allowed", "message" => "Method not allowed"}}

    assert json_response(post(build_conn(), "/", %{}), 405) ==
             %{"error" => %{"code" => "method_not_allowed", "message" => "Method not allowed"}}

    assert json_response(post(build_conn(), "/api/v1/MT-1", %{}), 405) ==
             %{"error" => %{"code" => "method_not_allowed", "message" => "Method not allowed"}}

    assert json_response(get(build_conn(), "/unknown"), 404) ==
             %{"error" => %{"code" => "not_found", "message" => "Route not found"}}

    state_payload = json_response(get(build_conn(), "/api/v1/state"), 200)

    assert state_payload ==
             %{
               "generated_at" => state_payload["generated_at"],
               "error" => %{"code" => "snapshot_unavailable", "message" => "Snapshot unavailable"}
             }

    assert json_response(post(build_conn(), "/api/v1/refresh", %{}), 503) ==
             %{
               "error" => %{
                 "code" => "orchestrator_unavailable",
                 "message" => "Orchestrator is unavailable"
               }
             }
  end

  test "phoenix observability api preserves snapshot timeout behavior" do
    timeout_orchestrator = Module.concat(__MODULE__, :TimeoutOrchestrator)
    {:ok, _pid} = SlowOrchestrator.start_link(name: timeout_orchestrator)
    start_test_endpoint(orchestrator: timeout_orchestrator, snapshot_timeout_ms: 1)

    timeout_payload = json_response(get(build_conn(), "/api/v1/state"), 200)

    assert timeout_payload ==
             %{
               "generated_at" => timeout_payload["generated_at"],
               "error" => %{"code" => "snapshot_timeout", "message" => "Snapshot timed out"}
             }
  end

  test "dashboard bootstraps liveview from embedded static assets" do
    orchestrator_name = Module.concat(__MODULE__, :AssetOrchestrator)

    {:ok, _pid} =
      StaticOrchestrator.start_link(
        name: orchestrator_name,
        snapshot: static_snapshot(),
        refresh: %{
          queued: true,
          coalesced: false,
          requested_at: DateTime.utc_now(),
          operations: ["poll"]
        }
      )

    start_test_endpoint(orchestrator: orchestrator_name, snapshot_timeout_ms: 50)

    html = html_response(get(build_conn(), "/legacy"), 200)
    assert html =~ ~r|/dashboard\.css\?v=[0-9a-f]{12}|

    assert html =~
             ~r|<link rel="icon" type="image/png" sizes="128x128" href="/favicon\.png\?v=[0-9a-f]{12}">|

    assert html =~ "/vendor/phoenix_html/phoenix_html.js"
    assert html =~ "/vendor/phoenix/phoenix.js"
    assert html =~ "/vendor/phoenix_live_view/phoenix_live_view.js"
    refute html =~ "/assets/app.js"
    refute html =~ "<style>"

    dashboard_css = response(get(build_conn(), "/dashboard.css"), 200)
    assert dashboard_css =~ ":root {"
    assert dashboard_css =~ ".status-badge-live"
    assert dashboard_css =~ "[data-phx-main].phx-connected .status-badge-live"
    assert dashboard_css =~ "[data-phx-main].phx-connected .status-badge-offline"
    assert dashboard_css =~ "text-decoration-thickness: 1px"

    favicon_conn = get(build_conn(), "/favicon.png")
    assert response(favicon_conn, 200) == File.read!("priv/static/favicon.png")
    assert Plug.Conn.get_resp_header(favicon_conn, "content-type") == ["image/png; charset=utf-8"]

    phoenix_html_js = response(get(build_conn(), "/vendor/phoenix_html/phoenix_html.js"), 200)
    assert phoenix_html_js =~ "phoenix.link.click"

    phoenix_js = response(get(build_conn(), "/vendor/phoenix/phoenix.js"), 200)
    assert phoenix_js =~ "var Phoenix = (() => {"

    live_view_js =
      response(get(build_conn(), "/vendor/phoenix_live_view/phoenix_live_view.js"), 200)

    assert live_view_js =~ "var LiveView = (() => {"
  end

  test "dashboard liveview renders and refreshes over pubsub" do
    orchestrator_name = Module.concat(__MODULE__, :DashboardOrchestrator)
    snapshot = static_snapshot()

    {:ok, orchestrator_pid} =
      StaticOrchestrator.start_link(
        name: orchestrator_name,
        snapshot: snapshot,
        refresh: %{
          queued: true,
          coalesced: true,
          requested_at: DateTime.utc_now(),
          operations: ["poll"]
        }
      )

    start_test_endpoint(orchestrator: orchestrator_name, snapshot_timeout_ms: 50)

    {:ok, view, html} = live(build_conn(), "/legacy")
    assert html =~ "Operations Dashboard"
    assert html =~ "MT-HTTP"
    assert html =~ "MT-RETRY"
    assert html =~ "MT-BLOCKED"
    assert html =~ ~s(href="https://example.org/issues/MT-HTTP")
    assert html =~ ~s(href="https://example.org/issues/MT-RETRY")
    assert html =~ ~s(href="https://example.org/issues/MT-BLOCKED")
    assert html =~ ~s(aria-label="Open MT-HTTP in the issue tracker")
    assert html =~ "rendered"
    assert html =~ "turn blocked: waiting for user input"
    assert html =~ "Runtime"
    assert html =~ "Live"
    assert html =~ "Disconnected"
    assert html =~ "Copy ID"
    assert html =~ "Latest activity"
    refute html =~ "data-runtime-clock="
    refute html =~ "setInterval(refreshRuntimeClocks"
    refute html =~ "Refresh now"
    refute html =~ "Transport"
    assert html =~ "status-badge-live"
    assert html =~ "status-badge-offline"

    updated_snapshot =
      put_in(snapshot.running, [
        %{
          issue_id: "issue-http",
          identifier: "MT-HTTP",
          issue_url: "javascript:alert('nope')",
          state: "In Progress",
          session_id: "thread-http",
          turn_count: 8,
          last_codex_event: :notification,
          last_codex_message: %{
            event: :notification,
            message: %{
              payload: %{
                "method" => "codex/event/agent_message_content_delta",
                "params" => %{
                  "msg" => %{
                    "content" => "structured update"
                  }
                }
              }
            }
          },
          last_codex_timestamp: DateTime.utc_now(),
          codex_input_tokens: 10,
          codex_output_tokens: 12,
          codex_total_tokens: 22,
          started_at: DateTime.utc_now()
        }
      ])

    :sys.replace_state(orchestrator_pid, fn state ->
      Keyword.put(state, :snapshot, updated_snapshot)
    end)

    StatusDashboard.notify_update()

    assert_eventually(fn ->
      render(view) =~ "agent message content streaming: structured update"
    end)

    refute render(view) =~ "javascript:alert"
  end

  test "dashboard liveview renders an unavailable state without crashing" do
    start_test_endpoint(
      orchestrator: Module.concat(__MODULE__, :MissingDashboardOrchestrator),
      snapshot_timeout_ms: 5
    )

    {:ok, _view, html} = live(build_conn(), "/legacy")
    assert html =~ "Snapshot unavailable"
    assert html =~ "snapshot_unavailable"
  end

  test "http server serves embedded assets, accepts form posts, and rejects invalid hosts" do
    spec = HttpServer.child_spec(port: 0)
    assert spec.id == HttpServer
    assert spec.start == {HttpServer, :start_link, [[port: 0]]}

    assert :ignore = HttpServer.start_link(port: nil)
    assert HttpServer.bound_port() == nil

    snapshot = static_snapshot()
    orchestrator_name = Module.concat(__MODULE__, :BoundPortOrchestrator)

    refresh = %{
      queued: true,
      coalesced: false,
      requested_at: DateTime.utc_now(),
      operations: ["poll"]
    }

    server_opts = [
      host: "127.0.0.1",
      port: 0,
      orchestrator: orchestrator_name,
      snapshot_timeout_ms: 50
    ]

    start_supervised!({StaticOrchestrator, name: orchestrator_name, snapshot: snapshot, refresh: refresh})

    start_supervised!({HttpServer, server_opts})

    port = wait_for_bound_port()
    assert port == HttpServer.bound_port()

    response = Req.get!("http://127.0.0.1:#{port}/api/v1/state")
    assert response.status == 200
    assert response.body["counts"] == %{"running" => 1, "retrying" => 1, "blocked" => 1}

    dashboard_css = Req.get!("http://127.0.0.1:#{port}/dashboard.css")
    assert dashboard_css.status == 200
    assert dashboard_css.body =~ ":root {"

    phoenix_js = Req.get!("http://127.0.0.1:#{port}/vendor/phoenix/phoenix.js")
    assert phoenix_js.status == 200
    assert phoenix_js.body =~ "var Phoenix = (() => {"

    refresh_response =
      Req.post!("http://127.0.0.1:#{port}/api/v1/refresh",
        headers: [{"content-type", "application/x-www-form-urlencoded"}],
        body: ""
      )

    assert refresh_response.status == 202
    assert refresh_response.body["queued"] == true

    method_not_allowed_response =
      Req.post!("http://127.0.0.1:#{port}/api/v1/state",
        headers: [{"content-type", "application/x-www-form-urlencoded"}],
        body: ""
      )

    assert method_not_allowed_response.status == 405
    assert method_not_allowed_response.body["error"]["code"] == "method_not_allowed"

    assert {:error, _reason} = HttpServer.start_link(host: "bad host", port: 0)
  end

  test "the operator stop button submits the exact start identity of the selected run" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory")
    issue = dashboard_issue("DEMO-177", "Foundation", "Waiting for input")
    snapshot = static_snapshot()
    run = %{hd(snapshot.running) | issue_id: issue.id, identifier: issue.identifier, started_at: ~U[2026-11-18 12:30:45.123456Z]}
    snapshot = Map.put(%{snapshot | running: [run]}, :operator, %{paused: false, error: nil, holds: %{}, instructions: %{}})
    orchestrator = Module.concat(__MODULE__, :StopButton)
    start_supervised!({StaticOrchestrator, name: orchestrator, snapshot: snapshot, recipient: self()})
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [issue]} end})
    assert_eventually(fn -> OperatorBoard.snapshot().issues != [] end)
    start_test_endpoint(orchestrator: orchestrator, operator_controls_enabled: true)

    {:ok, view, _html} = live(build_conn(), "/legacy")
    view |> element("button[phx-click=stop]") |> render_click()
    assert_received {:stop_clicked, %{"identifier" => "DEMO-177", "started_at" => "2026-11-18T12:30:45.123456Z"}}
  end

  test "operator dashboard keeps issue selection within the active filter" do
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory")

    active = %{
      static_snapshot()
      | running: [],
        blocked: [],
        retrying: []
    }

    snapshot = Map.put(active, :operator, %{paused: true, error: nil, holds: %{}, instructions: %{}})
    orchestrator = Module.concat(__MODULE__, :OperatorDashboard)
    start_supervised!({StaticOrchestrator, name: orchestrator, snapshot: snapshot, refresh: %{queued: true}})

    blocked =
      dashboard_issue("DEMO-177", "Foundation", "BLOCKED at Chromium E2E")
      |> Map.merge(%{
        workspace: "/tmp/foundation",
        host_receipt_required: true,
        verification: %{"status" => "passed", "source_sha256" => "fixture", "output" => "6 passed", "finished_at" => "2026-11-08T13:40:15Z"}
      })

    long_action = "Read all of the saved engineering and product decisions before resolving the outstanding account policy question and returning this issue to Todo."
    pending = dashboard_issue("DEMO-178", "Public website", "BLOCKED by the foundation") |> Map.put(:next_action, long_action)
    backlog = dashboard_issue("DEMO-179", "Create an account", nil)
    items = start_supervised!({Agent, fn -> [blocked, pending, backlog] end})
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, Agent.get(items, & &1)} end})
    assert_eventually(fn -> length(OperatorBoard.snapshot().issues) == 3 end)
    start_test_endpoint(orchestrator: orchestrator, operator_controls_enabled: true)

    {:ok, view, _html} = live(build_conn(), "/legacy")
    assert has_element?(view, "h3#selected-issue-title", "Foundation")
    assert has_element?(view, ".receipt-line", "Passed")
    assert has_element?(view, "details.return-form", "Review return to Todo")
    assert has_element?(view, "#telegram-settings", "Preview only")
    assert has_element?(view, ".issues-panel + #project-milestones")
    assert has_element?(view, ".issue-view-layout--split .issue-list")
    refute has_element?(view, "#telegram-token")
    refute has_element?(view, "button.issue-row", "Create an account")

    view |> form("form.issue-picker", %{"id" => pending.id}) |> render_change()
    assert has_element?(view, "h3#selected-issue-title", "Public website")
    assert has_element?(view, ".checkpoint-next-action", "Read the saved instruction in the details below.")
    assert has_element?(view, "#issue-blocker-DEMO-178 .saved-next-action", long_action)
    refute has_element?(view, ".receipt-line", "Passed")

    view |> element(~s(button[phx-value-filter="all"])) |> render_click()
    assert has_element?(view, "table.issue-table", "Create an account")
    assert has_element?(view, ".issues-panel + #project-milestones")
    refute has_element?(view, ".issue-view-layout--split")
    refute has_element?(view, "dialog")
    view |> form("form.table-search", %{"search" => "account"}) |> render_change()
    refute has_element?(view, "table.issue-table", "Foundation")
    view |> element(~s(button[phx-value-id="DEMO-179"])) |> render_click()
    assert has_element?(view, "dialog h3#selected-issue-title", "Create an account")
    view |> form("form.table-search", %{"search" => "account"}) |> render_change()
    assert has_element?(view, "dialog h3#selected-issue-title", "Create an account")

    Agent.update(items, fn issues ->
      Enum.map(issues, fn
        %{id: "DEMO-179"} = issue -> %{issue | title: "Create an account updated", workpad: "Updated saved checkpoint"}
        issue -> issue
      end)
    end)

    view |> element("button", "Refresh board") |> render_click()
    assert_eventually(fn -> has_element?(view, "dialog h3#selected-issue-title", "Create an account updated") end)
    assert has_element?(view, ~s(input#issue-search[value="account"]))
    assert has_element?(view, "dialog details", "Updated saved checkpoint")
    refute has_element?(view, "table.issue-table", "Foundation")

    send(view.pid, :runtime_tick)
    assert has_element?(view, "dialog h3#selected-issue-title", "Create an account updated")
    view |> element("button[data-drawer-close]") |> render_click()
    refute has_element?(view, "dialog")
    send(view.pid, :observability_updated)
    refute has_element?(view, "dialog")

    view |> element(~s(button[phx-value-filter="board"])) |> render_click()
    assert has_element?(view, ~s(.board-lane[aria-label="Backlog"]), "Create an account")
    view |> element(~s(.board-lane button[phx-value-id="DEMO-178"])) |> render_click()
    assert has_element?(view, "dialog h3#selected-issue-title", "Public website")
    view |> element("button[data-drawer-close]") |> render_click()

    view |> element(~s(button[phx-value-filter="attention"])) |> render_click()
    assert has_element?(view, "h3#selected-issue-title", "Public website")

    done =
      dashboard_issue("DEMO-180", "Finished login", "Ready for authorized merge")
      |> Map.merge(%{
        state: "Done",
        state_type: "completed",
        attention: false,
        next_action: "Merge PR1 at historical-head.",
        workpad: "## Symphony Workpad\n### Next action\nMerge PR1 at historical-head."
      })

    Agent.update(items, &(&1 ++ [done]))
    view |> element("button", "Refresh board") |> render_click()
    assert_eventually(fn -> length(OperatorBoard.snapshot().issues) == 4 end)
    view |> element(~s(button[phx-value-filter="board"])) |> render_click()
    refute has_element?(view, ~s(.board-lane[aria-label="Done"] .issue-row-stage))
    view |> element(~s(.board-lane button[phx-value-id="DEMO-180"])) |> render_click()
    refute has_element?(view, "dialog .checkpoint-next-action")
    refute has_element?(view, "dialog #issue-blocker-DEMO-180")
    assert has_element?(view, "dialog #issue-workpad-DEMO-180", "Merge PR1 at historical-head.")

    Agent.update(items, &Enum.map(&1, fn item -> %{item | attention: false} end))
    view |> element("button", "Refresh board") |> render_click()
    assert_eventually(fn -> Enum.all?(OperatorBoard.snapshot().issues, &(!&1.attention)) end)
    view |> element(~s(button[phx-value-filter="attention"])) |> render_click()
    assert has_element?(view, ".issues-panel .queue-empty", "No issues need attention.")
    refute has_element?(view, ".issue-view-layout--split")
  end

  test "design system serves synthetic examples only in a loopback preview" do
    workflow = Workflow.workflow_file_path()
    write_workflow_file!(workflow, tracker_kind: "linear")
    start_test_endpoint(operator_controls_enabled: true)
    assert build_conn() |> get("/legacy/design-system") |> response(404) == "Not Found"

    write_workflow_file!(workflow, tracker_kind: "memory", server_port: 0)
    assert OperatorTelegram.start_link() == :ignore
    {:ok, view, _html} = live(build_conn(), "/legacy/design-system")
    assert has_element?(view, ".issues-panel .queue-empty", "No issues need attention.")

    view |> form(~s(form[phx-change="choose_example"]), %{"example" => "populated"}) |> render_change()
    assert has_element?(view, ".issue-view-layout--split h3", "Confirm the pick ticket format")
    view |> element(~s(button[phx-value-id="INV-102"])) |> render_click()
    assert has_element?(view, ".issue-view-results h3", "long item name")

    view |> element(~s(button[phx-value-filter="all"])) |> render_click()
    assert has_element?(view, ".issues-panel .issue-table")
    view |> element(~s(button[phx-value-id="INV-102"])) |> render_click()
    assert has_element?(view, "dialog h3", "long item name")
    view |> element("button[data-drawer-close]") |> render_click()
    refute has_element?(view, "dialog")
  end

  test "Telegram test question displays its private reply on the live dashboard" do
    workflow = Workflow.workflow_file_path()
    root = Path.dirname(workflow)

    write_workflow_file!(workflow,
      workspace_root: root,
      tracker_project_slug: "legacy-telegram-fixture",
      tracker_endpoint: "http://127.0.0.1:1/graphql"
    )

    snapshot =
      static_snapshot()
      |> Map.merge(%{running: [], blocked: [], retrying: [], operator: %{paused: true, error: nil, holds: %{}, instructions: %{}}})

    orchestrator = Module.concat(__MODULE__, :TelegramDashboard)
    start_supervised!({StaticOrchestrator, name: orchestrator, snapshot: snapshot, refresh: %{queued: true}})
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, []} end})
    path = Path.join(root, "telegram.json")

    credentials = %{
      "token" => "123456:fixture_token_abcdefghijklmnopqrstuvwxyz",
      "username" => "factory_fixture_bot",
      "chat_id" => 7,
      "user_id" => 7
    }

    assert :ok = OperatorState.save(path, credentials)
    parent = self()
    request = fn _token, method, params -> dashboard_telegram_request(parent, method, params) end
    start_supervised!({OperatorTelegram, credentials_path: path, request: request})
    start_test_endpoint(orchestrator: orchestrator, operator_controls_enabled: true)

    {:ok, view, _html} = live(build_conn(), "/legacy")
    assert has_element?(view, "#telegram-settings", "Connected")
    view |> element("#telegram-test-question") |> render_click()
    assert_receive {:dashboard_telegram, "sendMessage", params}
    assert params["text"] =~ "TEST ONLY"
    assert_eventually(fn -> has_element?(view, ".telegram-last-test", "Waiting for your reply") end)
    [[button, _]] = params["reply_markup"]["inline_keyboard"]

    callback = %{
      "id" => "dashboard-test-reply",
      "data" => button["callback_data"],
      "from" => %{"id" => 7},
      "message" => %{"message_id" => 77, "chat" => %{"id" => 7, "type" => "private"}}
    }

    assert_receive {:dashboard_telegram_poll, task}
    send(task, {:updates, [%{"update_id" => 1, "callback_query" => callback}]})
    assert_eventually(fn -> has_element?(view, ".telegram-last-test", "Accepted") end)
    assert has_element?(view, "#telegram-test-time[datetime]")
    assert GenServer.call(orchestrator, :snapshot) == snapshot
  end

  test "session history keeps run, filter, and older events through board updates" do
    alias SymphonyElixir.RunHistory

    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory")
    {:ok, history_path} = SymphonyElixir.PathSafety.canonicalize(Path.join(Path.dirname(Workflow.workflow_file_path()), "history"))
    history = start_supervised!({RunHistory, name: nil, path: history_path})
    item = dashboard_issue("DEMO-178", "Public website", "BLOCKED pending integration")
    issue = %{id: item.id, identifier: item.identifier, title: item.title}
    {:ok, run_id} = RunHistory.start_run(issue, [], history)

    for number <- 1..60 do
      RunHistory.record(
        run_id,
        %{
          event: :notification,
          payload: %{"method" => "item/completed", "params" => %{"item" => %{"type" => "agentMessage", "channel" => "commentary", "text" => "Saved public update #{number}."}}}
        },
        history
      )
    end

    :ok = RunHistory.finish(run_id, :completed, history)

    snapshot =
      static_snapshot()
      |> Map.merge(%{
        running: [],
        blocked: [],
        retrying: [],
        operator: %{paused: true, error: nil, holds: %{}, instructions: %{}},
        queue_review: %{status: "no_match", message: "No ready issue found."}
      })

    orchestrator = Module.concat(__MODULE__, :HistoryDashboard)
    start_supervised!({StaticOrchestrator, name: orchestrator, snapshot: snapshot, refresh: %{queued: true}})
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end})
    assert_eventually(fn -> length(OperatorBoard.snapshot().issues) == 1 end)
    start_test_endpoint(orchestrator: orchestrator, operator_controls_enabled: true, run_history: history)

    {:ok, view, _html} = live(build_conn(), "/legacy")
    assert has_element?(view, "#project-milestones", "No ready issue found.")

    for {status, label} <- [{"reviewing", "Backlog review running"}, {"error", "Backlog review failed"}] do
      :sys.replace_state(orchestrator, fn state ->
        Keyword.update!(state, :snapshot, &Map.put(&1, :queue_review, %{status: status, message: "Review detail."}))
      end)

      send(view.pid, :observability_updated)
      assert has_element?(view, ".board-tools [aria-live=polite] button", label)
      assert has_element?(view, "#project-milestones #operator-linear-checked")
      refute has_element?(view, ".board-tools #operator-linear-checked")
      assert has_element?(view, "#backlog-review-details[tabindex='-1']", "Review detail.")
    end

    view |> form("form[phx-change=history_run]", %{"run_id" => run_id}) |> render_change()
    view |> form("form[phx-change=history_kind]", %{"kind" => "message"}) |> render_change()
    assert has_element?(view, ".history-timeline", "Saved public update 60.")
    refute has_element?(view, ".history-timeline", "Saved public update 1.")
    view |> element("button", "Load older events") |> render_click()
    assert has_element?(view, ".history-timeline", "Saved public update 1.")
    refute has_element?(view, ".history-timeline", "Run finished")

    {:ok, newer_run} = RunHistory.start_run(issue, [], history)
    assert newer_run != run_id
    send(view.pid, :observability_updated)
    assert has_element?(view, ~s(select[name=run_id] option[value="#{run_id}"][selected]))
    assert has_element?(view, ~s(select[name=kind] option[value=message][selected]))
    assert has_element?(view, ".history-timeline", "Saved public update 1.")
    assert has_element?(view, ".session-history", "completed run means the session ended")

    render_click(view, "session_history", %{"id" => item.id})
    assert has_element?(view, "dialog .session-history[open]")
    assert has_element?(view, ~s(dialog select[name=run_id] option[value="#{run_id}"][selected]))

    view |> form("form[phx-change=history_kind]", %{"kind" => "error"}) |> render_change()
    assert has_element?(view, ".session-history", "No events of this type.")
    refute has_element?(view, ".history-timeline")
  end

  defp dashboard_telegram_request(parent, "getUpdates", _params) do
    send(parent, {:dashboard_telegram_poll, self()})

    receive do
      {:updates, updates} -> {:ok, updates}
    end
  end

  defp dashboard_telegram_request(parent, method, params) do
    send(parent, {:dashboard_telegram, method, params})
    {:ok, %{"message_id" => 77}}
  end

  defp dashboard_issue(id, title, stage) do
    OperatorBoard.work_item(%{
      "id" => id,
      "identifier" => id,
      "title" => title,
      "updatedAt" => "2026-11-08T13:40:15Z",
      "state" => %{"name" => "Backlog", "type" => "backlog"},
      "comments" => %{"nodes" => [%{"body" => "## Symphony Workpad\n- Stage: #{stage}"}]}
    })
  end

  defp start_test_endpoint(overrides) do
    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))
      |> Keyword.merge(overrides)

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})
  end

  defp static_snapshot do
    %{
      running: [
        %{
          issue_id: "issue-http",
          identifier: "MT-HTTP",
          issue_url: "https://example.org/issues/MT-HTTP",
          state: "In Progress",
          session_id: "thread-http",
          turn_count: 7,
          codex_app_server_pid: nil,
          last_codex_message: "rendered",
          last_codex_timestamp: nil,
          last_codex_event: :notification,
          codex_input_tokens: 4,
          codex_output_tokens: 8,
          codex_total_tokens: 12,
          started_at: DateTime.utc_now()
        }
      ],
      retrying: [
        %{
          issue_id: "issue-retry",
          identifier: "MT-RETRY",
          issue_url: "https://example.org/issues/MT-RETRY",
          attempt: 2,
          due_in_ms: 2_000,
          error: "boom"
        }
      ],
      blocked: [
        %{
          issue_id: "issue-blocked",
          identifier: "MT-BLOCKED",
          issue_url: "https://example.org/issues/MT-BLOCKED",
          state: "In Progress",
          error: "codex turn requires operator input",
          worker_host: "dm-dev2",
          workspace_path: "/workspaces/MT-BLOCKED",
          session_id: "thread-blocked",
          blocked_at: DateTime.utc_now(),
          last_codex_event: :turn_input_required,
          last_codex_message: %{
            event: :turn_input_required,
            message: %{"method" => "turn/input_required"},
            timestamp: DateTime.utc_now()
          },
          last_codex_timestamp: DateTime.utc_now()
        }
      ],
      codex_totals: %{input_tokens: 4, output_tokens: 8, total_tokens: 12, seconds_running: 42.5},
      rate_limits: %{"primary" => %{"remaining" => 11}}
    }
  end

  defp wait_for_bound_port do
    assert_eventually(fn ->
      is_integer(HttpServer.bound_port())
    end)

    HttpServer.bound_port()
  end

  defp assert_eventually(fun, attempts \\ 20)

  defp assert_eventually(fun, attempts) when attempts > 0 do
    if fun.() do
      true
    else
      Process.sleep(25)
      assert_eventually(fun, attempts - 1)
    end
  end

  defp assert_eventually(_fun, 0), do: flunk("condition not met in time")

  defp ensure_workflow_store_running do
    if Process.whereis(WorkflowStore) do
      :ok
    else
      case Supervisor.restart_child(SymphonyElixir.Supervisor, WorkflowStore) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end
    end
  end
end
