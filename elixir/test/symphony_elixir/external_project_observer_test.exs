defmodule SymphonyElixir.ExternalProjectObserverTest do
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias SymphonyElixir.{AgentRuntimeSupervisor, ExternalProjectControl, ExternalProjectObserver}
  alias SymphonyElixir.{OperatorBoard, OperatorOperations, OperatorScope, OperatorState}
  alias SymphonyElixirWeb.{Endpoint, Presenter}

  @endpoint Endpoint
  @project "fixture-factory"
  @run_id "96eb4576-76fe-434c-85fd-0781bdeaeb5b"
  @run %{
    "id" => @run_id,
    "issue" => "FIX-7",
    "phase" => "delivery",
    "stage" => "Implementation",
    "role" => "Senior Full-Stack Engineer",
    "summary" => "Implementing the receipt view.",
    "held" => false
  }
  @status %{"ok" => true, "owner" => "external", "project" => @project, "revision" => 3, "intake" => "enabled", "run" => @run, "nextAction" => "Review the receipt view."}

  setup do
    previous_settings = :sys.get_state(WorkflowStore)
    old_endpoint = Application.get_env(:symphony_elixir, Endpoint)
    env = Map.new(~w(SYMPHONY_INTAKE_OWNER SYMPHONY_PROJECT_ID SYMPHONY_CONTROL_SOCKET), &{&1, System.get_env(&1)})
    root = Path.join(System.tmp_dir!(), "ob-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    path = Path.join(root, "control.sock")

    on_exit(fn ->
      Enum.each(env, fn {k, v} -> restore_env(k, v) end)
      :sys.replace_state(WorkflowStore, fn _ -> previous_settings end)
      Application.put_env(:symphony_elixir, Endpoint, old_endpoint)
      File.rm_rf!(root)
    end)

    {:ok, root} = SymphonyElixir.PathSafety.canonicalize(root)
    endpoint = "http://127.0.0.1:9/graphql"
    opts = [tracker_endpoint: endpoint, tracker_project_slug: "fixture-board", workspace_root: root]
    write_workflow_file!(Workflow.workflow_file_path(), opts)
    profile = %{"id" => @project, "name" => "Fixture factory", "linear_project" => "fixture-board", "state_root" => root, "intake_owner" => "external"}
    :ok = OperatorState.save(Path.join(root, "identity.json"), %{"id" => @project, "linear_project" => "fixture-board", "tracker_endpoint" => endpoint})
    :sys.replace_state(WorkflowStore, &put_in(&1.settings.project, profile))
    System.put_env(%{"SYMPHONY_INTAKE_OWNER" => "external", "SYMPHONY_PROJECT_ID" => @project, "SYMPHONY_CONTROL_SOCKET" => path})

    {:ok, %{id: scope}} = OperatorScope.current()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, String.to_charlist(path)}, active: false, packet: :line])
    File.chmod!(path, 0o600)
    answers = start_supervised!({Agent, fn -> %{status: @status, reply: :normal, seen: []} end})
    Task.start_link(fn -> serve(listener, answers) end)
    %{root: root, path: path, scope: scope, answers: answers, endpoint: old_endpoint}
  end

  test "only the observer starts, reports its pinned owner without a nested status call, and never admits native work", c do
    opts = [name: ObserverSupervisor, task_supervisor_name: ObserverTasks, orchestrator_name: Observer]
    supervisor = start_supervised!({AgentRuntimeSupervisor, opts})
    assert %{intake_owner: "external", project_id: @project, external_control: %{run: %{issue: "FIX-7"}}} = snapshot()
    assert [{Observer, pid, :worker, [ExternalProjectObserver]} | _] = Supervisor.which_children(supervisor)
    assert {:error, :externally_managed} = Orchestrator.operator_control(Observer, :continue_intake)
    assert {:error, :externally_managed} = OperatorBoard.continue_intake(Observer)
    assert {:error, :externally_managed} = OperatorOperations.submit(%{"action" => "resume_intake"}, Observer)
    assert :unavailable = Orchestrator.request_refresh(Observer)
    send(pid, :tick)
    send(pid, {:retry_issue, "fixture", make_ref()})
    GenServer.cast(Observer, :unknown_native_command)
    assert %{running: [], retrying: [], blocked: []} = Orchestrator.snapshot(Observer, 1_000)
    assert [] = Task.Supervisor.children(ObserverTasks)
    count = length(frames(c))
    assert %{running: 1, blocked: 0} = Presenter.state_payload(Observer, 1_000).counts
    assert count == length(frames(c))

    Process.exit(pid, :kill)
    wait_for(fn -> is_pid(Process.whereis(Observer)) && Process.whereis(Observer) != pid end)
    assert %{intake_owner: "external", project_id: @project} = snapshot()
    assert [] = Task.Supervisor.children(ObserverTasks)

    Agent.update(c.answers, &put_in(&1.status["run"], nil))
    reload()
    assert %{running: 0, blocked: 0} = Presenter.state_payload(Observer, 1_000).counts

    System.put_env("SYMPHONY_PROJECT_ID", "another-project")
    reload()
    revoked = Orchestrator.snapshot(Observer, 1_000)
    assert %{intake_owner: "external", project_id: nil, external_control: %{available: false}} = revoked
    assert :unavailable = Orchestrator.scoped_snapshot(Observer, 1_000, c.scope)
    assert {:error, :stale_target} = ExternalProjectControl.command(c.scope, "pause", 3, nil)
    assert [] = Task.Supervisor.children(ObserverTasks)
  end

  test "socket reads and mutations validate project, private file mode, response, run id and revision", c do
    assert {:ok, %{available: true, run: %{id: @run_id}}} = ExternalProjectControl.status(@project)
    assert {:ok, %{intake: "paused", revision: 4}} = ExternalProjectControl.command(c.scope, "pause", 3, nil)
    assert {:error, :controller_refused} = ExternalProjectControl.command(c.scope, "resume", 3, nil)
    assert {:ok, %{revision: 5, run: %{held: true}}} = ExternalProjectControl.command(c.scope, "stop", 4, @run_id)
    resumed = ExternalProjectControl.command(c.scope, "resume-run", 5, @run_id)
    assert {:ok, %{revision: 6, intake: "paused", run: %{held: false}}} = resumed
    assert {:ok, %{revision: 7, intake: "enabled"}} = ExternalProjectControl.command(c.scope, "resume", 6, nil)
    assert {:error, :stale_target} = ExternalProjectControl.command(c.scope, "stop", 6, 5)
    assert {:error, :stale_target} = ExternalProjectControl.command(c.scope, "stop", 6, "another-run")
    assert {:error, :stale_target} = ExternalProjectControl.command(c.scope, "resume-run", -1, @run_id)

    changes = Enum.reject(frames(c), &(&1["action"] == "status"))
    assert Enum.all?(changes, &(&1["v"] == 1 && &1["project"] == @project && &1["requestId"] =~ ~r/\A[\da-f-]{36}\z/))
    assert length(Enum.uniq_by(changes, & &1["requestId"])) == length(changes)

    for reply <- [Map.put(@status, "project", "wrong"), Map.put(@status, "run", %{}), put_in(@status["run"]["id"], "bad-id")] do
      Agent.update(c.answers, &%{&1 | reply: Jason.encode!(reply)})
      assert {:error, :invalid_controller_status} = ExternalProjectControl.status(@project)
    end

    Agent.update(c.answers, &%{&1 | reply: "not json"})
    assert {:error, :operator_call_unconfirmed} = ExternalProjectControl.command(c.scope, "pause", 7, nil)
    File.chmod!(c.path, 0o666)
    assert {:error, :controller_unavailable} = ExternalProjectControl.status(@project)
    File.chmod!(c.path, 0o600)
    File.chmod!(c.root, 0o755)
    assert {:error, :controller_unavailable} = ExternalProjectControl.status(@project)
    File.chmod!(c.root, 0o700)
    System.delete_env("SYMPHONY_CONTROL_SOCKET")
    assert {:error, :controller_unavailable} = ExternalProjectControl.status(@project)
    System.delete_env("SYMPHONY_INTAKE_OWNER")
    assert Config.external_observer?()
  end

  test "the real dashboard binds the visible revision and run; stale, disconnected and legacy controls cannot write", c do
    start_supervised!({ExternalProjectObserver, name: Observer})
    snapshot()
    config = Keyword.merge(c.endpoint, server: false, secret_key_base: String.duplicate("c", 64), orchestrator: Observer, operator_controls_enabled: true)
    Application.put_env(:symphony_elixir, Endpoint, config)
    start_supervised!(Endpoint)

    assert %{"intake_owner" => "external", "project_id" => @project, "external_control" => %{"run" => %{"issue" => "FIX-7"}}} =
             build_conn() |> get("/api/v1/state") |> json_response(200)

    {:ok, view, _html} = live(build_conn(), "/factory")
    refresh(view)
    assert has_element?(view, "section[aria-label='External project workflow']", "Senior Full-Stack Engineer")
    assert has_element?(view, "dt", "Stage")
    assert has_element?(view, "dd", "Implementation")
    assert has_element?(view, "#external-stop-trigger", "Stop current run")
    assert {:error, :externally_managed} = OperatorOperations.browser(:pause, %{}, Observer, c.scope)

    view |> element(".intake-button", "Pause intake") |> render_click()
    assert render_async(view) =~ "Intake paused."
    assert has_element?(view, ".intake-button", "Resume intake")
    view |> element(".intake-button") |> render_click()
    assert render_async(view) =~ "Intake resumed."
    view |> element("#external-stop-trigger") |> render_click()
    refresh(view)
    assert has_element?(view, "#external-stop-confirmation", @run_id)
    view |> element("#external-stop-cancel") |> render_click()
    refute has_element?(view, "#external-stop-confirmation")
    view |> element("#external-stop-trigger") |> render_click()
    view |> element("button", "Confirm stop") |> render_click()
    assert render_async(view) =~ "this issue is held"
    assert has_element?(view, ".status-waiting", "Held")

    button = element(view, "button", "Resume held run")
    scope_token = render(view) |> Floki.parse_fragment!() |> Floki.find("[phx-value-action='resume-run']") |> Floki.attribute("phx-value-scope") |> hd()
    assert render_click(view, "external_run", %{"action" => "resume-run", "scope" => scope_token, "revision" => "3", "run" => @run_id}) =~ "run changed"
    assert render_click(view, "external_run", %{"action" => "resume-run", "scope" => scope_token, "revision" => "6", "run" => "another-run"}) =~ "run changed"
    assert render_click(view, "external_run", %{"action" => "resume-run", "scope" => "wrong", "revision" => "6", "run" => @run_id}) =~ "scope changed"
    button |> render_click()
    assert render_async(view) =~ "The held run resumed. Intake stays paused."
    assert has_element?(view, ".intake-button", "Resume intake")
    refute render(view) =~ "this issue is held"
    assert Enum.count(frames(c), &(&1["action"] == "resume-run")) == 1
    item = %{"id" => nil, "identifier" => "FIX-7", "title" => "Implement receipt view", "updatedAt" => "review-v1"}
    item = %{OperatorBoard.work_item(item) | id: "fixture-issue-id"}
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end})
    wait_for(fn -> OperatorBoard.snapshot().issues != [] end)
    {:ok, board, _} = live(build_conn(), "/factory/board?issue=FIX-7")
    refresh(board)
    assert has_element?(board, "[role=dialog] #external-stop-trigger, dialog #external-stop-trigger")

    view |> element("#external-stop-trigger") |> render_click()
    Agent.update(c.answers, &put_in(&1.status["revision"], 8))
    reload()
    refresh(view)
    refute has_element?(view, "#external-stop-confirmation")
    assert has_element?(view, "#external-run-notice[role=status]", "status changed")
    assert_push_event(view, "external-stop-expired", %{})
    assert render_click(view, "external_run", %{"action" => "stop", "scope" => scope_token, "revision" => "8", "run" => @run_id}) =~ "run changed"
    assert render_click(view, "ask_external_stop", %{"scope" => scope_token, "revision" => "7", "run" => @run_id}) =~ "Review the current run"
    Agent.update(c.answers, &put_in(&1.status["selected"], false))
    reload()
    assert refresh(view) =~ "Another project is selected"
    assert has_element?(view, ".intake-button[disabled]", "Resume intake")
    assert render_click(view, "intake", %{"action" => "resume", "scope" => scope_token, "revision" => "8"}) =~ "run changed"
    Agent.update(c.answers, &put_in(&1.status["selected"], true))

    for {phase, label} <- [{"needs_decision", "Waiting for a decision"}, {"blocked", "Blocked"}] do
      Agent.update(c.answers, &put_in(&1.status["run"]["phase"], phase))
      reload()
      refresh(view)
      assert has_element?(view, ".status-waiting", label)
      assert %{running: 0, blocked: 1} = Presenter.state_payload(Observer, 1_000).counts
    end

    Agent.update(c.answers, &put_in(&1.status["run"]["active"], false))
    Agent.update(c.answers, &put_in(&1.status["run"]["phase"], "done"))
    reload()
    refresh(view)
    assert has_element?(view, ".status-complete", "Done")
    refute has_element?(view, "#external-stop-trigger")
    assert %{running: 0} = Presenter.state_payload(Observer, 1_000).counts
    Agent.update(c.answers, &put_in(&1.status["run"]["role"], ""))
    reload()
    assert refresh(view) =~ "Unreported"

    File.chmod!(c.path, 0o666)
    reload()
    assert refresh(view) =~ "project controller is unavailable"
    refute has_element?(view, ".intake-button")
    refute has_element?(view, "button", "Confirm stop")

    assert %{"intake_owner" => "external", "project_id" => @project, "external_control" => %{"available" => false}} =
             build_conn() |> get("/api/v1/state") |> json_response(200)

    assert {:error, :externally_managed} = OperatorOperations.browser(:resume_intake, %{}, Observer, c.scope)

    {:ok, settings, _} = live(build_conn(), "/factory/settings?tab=telegram")
    assert refresh(settings) =~ "The external controller handles project status"
    assert has_element?(settings, ".settings-readout", "Shared pairing unconfirmed")
    refute has_element?(settings, "input[name=token]")
    credentials = Path.join(c.root, "absent-telegram-credentials")
    telegram = start_supervised!({SymphonyElixir.OperatorTelegram, credentials_path: credentials})
    assert {:error, :externally_managed} = SymphonyElixir.OperatorTelegram.setup(telegram, "unused", c.scope)
    assert {:error, :externally_managed} = SymphonyElixir.OperatorTelegram.renew_pairing(telegram, c.scope)
    refute File.exists?(credentials)
    {:ok, settings, _} = live(build_conn(), "/factory/settings?tab=runtime")
    assert refresh(settings) =~ "Intake owner"
    refute has_element?(settings, "dt", "Worker capacity")

    File.chmod!(c.path, 0o600)
    Agent.update(c.answers, &%{&1 | status: @status})
    reload()
    refresh(view)
    view |> element("#external-stop-trigger") |> render_click()
    stopping = @status |> put_in(["run", "phase"], "stopping") |> put_in(["run", "held"], true)
    Agent.update(c.answers, &%{&1 | reply: Jason.encode!(%{stopping | "intake" => "paused", "revision" => 4})})
    view |> element("button", "Confirm stop") |> render_click()
    assert render_async(view) =~ "Intake is paused while the previous worker exits."
    assert has_element?(view, ".status-waiting", "Stopping")
    assert has_element?(view, "button[disabled]", "Resume held run")
    resume = %{"action" => "resume-run", "scope" => scope_token, "revision" => "4", "run" => @run_id}
    assert render_click(view, "external_run", resume) =~ "run changed"
    assert Enum.count(frames(c), &(&1["action"] == "resume-run")) == 1
  end

  test "board moves use the selected external controller and leave its owner answers in Telegram", c do
    Agent.update(c.answers, fn state ->
      status = state.status |> Map.put("boardMove", true) |> put_in(["run", "phase"], "needs_decision")
      %{state | status: status}
    end)

    start_supervised!({ExternalProjectObserver, name: Observer})
    snapshot()
    config = Keyword.merge(c.endpoint, server: false, secret_key_base: String.duplicate("c", 64), orchestrator: Observer, operator_controls_enabled: true)
    Application.put_env(:symphony_elixir, Endpoint, config)
    start_supervised!(Endpoint)

    ready = board_issue("FIX-8", "Backlog", "backlog")
    waiting = board_issue("FIX-7", "In Progress", "started")
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [ready, waiting]} end})
    wait_for(fn -> OperatorBoard.snapshot_for(c.scope).updated_at end)

    {:ok, view, _html} = live(build_conn(), "/factory/board?view=board")
    refresh(view)
    assert has_element?(view, ".board-lane[aria-label=Blocked]", "Waiting for owner · Telegram")
    assert has_element?(view, ".board-lane[aria-label=Blocked]", "Linear · In Progress")
    refute has_element?(view, ".board-lane [phx-click=open_board_request]")
    view |> element("button[phx-click=move_board_issue]") |> render_click()
    assert render_async(view) =~ "FIX-8 · Moved to Todo in Linear."

    assert [%{"revision" => 3, "issue" => %{"id" => "FIX-8", "identifier" => "FIX-8", "revision" => revision}}] =
             Enum.filter(frames(c), &(&1["action"] == "move-to-todo"))

    assert revision == ready.revision
    assert {:error, :stale_target} = ExternalProjectControl.move_to_todo(c.scope, -1, ready)

    Agent.update(c.answers, &%{&1 | reply: Jason.encode!(Map.put(@status, "movedIssue", "another-issue"))})
    assert {:error, :controller_refused} = ExternalProjectControl.move_to_todo(c.scope, 3, ready)
    refused = %{"ok" => false, "project" => @project, "error" => "board_move_unconfirmed"}
    Agent.update(c.answers, &%{&1 | reply: Jason.encode!(refused)})
    assert {:error, :board_move_unconfirmed} = ExternalProjectControl.move_to_todo(c.scope, 3, ready)

    Agent.update(c.answers, &%{&1 | reply: :normal, status: Map.delete(&1.status, "boardMove")})
    reload()
    refresh(view)
    assert has_element?(view, "button[phx-click=move_board_issue][disabled]")
  end

  defp frames(context), do: Agent.get(context.answers, & &1.seen)

  defp refresh(view) do
    send(view.pid, :runtime_refresh)
    render(view)
  end

  defp reload do
    GenServer.cast(Observer, :refresh)
    :sys.get_state(Observer)
  end

  defp snapshot do
    wait_for(fn ->
      case Orchestrator.snapshot(Observer, 1_000) do
        %{project_id: @project, external_control: %{available: true}} = status -> status
        _ -> nil
      end
    end)
  end

  defp wait_for(fun, attempts \\ 100)
  defp wait_for(_fun, 0), do: flunk("Observer did not reach the expected state")

  defp wait_for(fun, left) do
    fun.() ||
      (
        Process.sleep(10)
        wait_for(fun, left - 1)
      )
  end

  defp serve(listener, answers) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        reply_to(socket, answers)
        :gen_tcp.close(socket)
        serve(listener, answers)

      {:error, :closed} ->
        :ok
    end
  end

  defp reply_to(socket, answers) do
    {:ok, line} = :gen_tcp.recv(socket, 0, 1_000)
    request = Jason.decode!(line)

    response =
      Agent.get_and_update(answers, fn state ->
        {reply, status} = fixture_reply(state, request)
        {reply, %{state | status: status, seen: [request | state.seen]}}
      end)

    :gen_tcp.send(socket, [response, "\n"])
  end

  defp fixture_reply(%{reply: reply, status: status}, _request) when is_binary(reply), do: {reply, status}
  defp fixture_reply(%{status: status}, %{"action" => "status"}), do: {Jason.encode!(status), status}

  defp fixture_reply(%{status: %{"revision" => revision} = status}, %{"action" => "move-to-todo", "revision" => revision, "issue" => %{"id" => id}}),
    do: {Jason.encode!(Map.put(status, "movedIssue", id)), status}

  defp fixture_reply(%{status: %{"revision" => revision} = status}, %{"action" => action, "revision" => revision} = request) do
    next =
      case {action, request["run"]} do
        {"pause", nil} -> %{status | "intake" => "paused"}
        {"resume", nil} -> %{status | "intake" => "enabled"}
        {"stop", @run_id} -> put_in(%{status | "intake" => "paused"}, ["run", "held"], true)
        {"resume-run", @run_id} -> put_in(status, ["run", "held"], false)
      end
      |> Map.put("revision", revision + 1)

    {Jason.encode!(next), next}
  end

  defp fixture_reply(%{status: status}, _), do: {Jason.encode!(%{"ok" => false, "error" => "stale revision"}), status}

  defp board_issue(id, name, type) do
    %{
      id: id,
      identifier: id,
      title: "Fixture #{id}",
      revision: "2026-11-23T10:00:00Z",
      state: name,
      state_type: type,
      stage: nil,
      milestone: nil,
      attention: false,
      decision: nil,
      comments_incomplete: false,
      priority: 0
    }
  end
end
