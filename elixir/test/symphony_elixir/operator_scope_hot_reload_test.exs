defmodule SymphonyElixir.OperatorScopeHotReloadTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{OperatorBoard, OperatorScope, OperatorState, PathSafety, RunHistory}
  alias SymphonyElixirWeb.Presenter

  defmodule LinearFixture do
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(observer), do: observer

    @impl true
    def call(conn, observer) do
      {:ok, body, conn} = read_body(conn)
      query = Jason.decode!(body)
      [credential] = get_req_header(conn, "authorization")
      {status, result} = reply(conn.request_path, query, credential, observer)
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(result))
    end

    defp reply("/worker", %{"query" => "query SymphonyLinearPoll" <> _, "variables" => vars}, credential, observer) do
      if "In Progress" in vars["stateNames"] do
        worker_query(:poll, vars, credential, observer)
      else
        {200, collection([])}
      end
    end

    defp reply("/worker", %{"query" => "query SymphonyLinearIssuesById" <> _, "variables" => vars}, credential, observer),
      do: worker_query(:ids, vars, credential, observer)

    defp reply(_path, %{"query" => "query SymphonyOperatorBoard" <> _, "variables" => vars}, credential, observer) do
      send(observer, {:board_page, self(), vars["projectSlug"], credential, vars["after"]})

      receive do
        {:board_response, status, payload} -> {status, payload}
      after
        5_000 -> {504, %{}}
      end
    end

    defp reply(_path, %{"query" => "query SymphonyLinearIssuesById" <> _, "variables" => vars}, _credential, observer) do
      send(observer, {:issue_refresh, vars["projectSlug"], vars["ids"]})
      {200, collection([])}
    end

    defp reply(_path, _query, _credential, _observer), do: {200, collection([])}

    defp worker_query(kind, vars, credential, observer) do
      send(observer, {:worker_query, self(), kind, vars["projectSlug"], credential})

      receive do
        {:worker_response, issues} -> {200, collection(issues)}
      after
        3_000 -> {400, %{}}
      end
    end

    def collection(nodes, cursor \\ nil) do
      info = %{"hasNextPage" => is_binary(cursor), "endCursor" => cursor}
      %{"data" => %{"issues" => %{"nodes" => nodes, "pageInfo" => info}}}
    end
  end

  defmodule BoundReadFixture do
    def fetch_issues_by_ids(ids), do: {:ok, Enum.map(ids, &%Issue{id: &1, identifier: "BOUND-1"})}
    def fetch_issues_by_states(states), do: {:ok, Enum.map(states, &%Issue{id: "bound", state: &1})}
  end

  setup do
    root = Path.join(Path.dirname(Workflow.workflow_file_path()), "scope-workspace")
    File.mkdir_p!(root)
    {:ok, root} = PathSafety.canonicalize(root)
    listener = start_supervised!({Bandit, plug: {LinearFixture, self()}, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {_address, port}} = ThousandIsland.listener_info(listener)
    %{root: root, endpoint: "http://127.0.0.1:#{port}/graphql", worker_endpoint: "http://127.0.0.1:#{port}/worker"}
  end

  test "bound tracker reads select the admitted adapter and preserve provider overrides", context do
    select_scope(context, "scope-alpha")
    tracker = Config.settings!().tracker

    adapters = [
      {"asana", :asana_client_module},
      {"github", :github_client_module},
      {"gitlab", :gitlab_client_module},
      {"jira", :jira_client_module},
      {"linear", :linear_client_module}
    ]

    previous = Map.new(adapters, fn {_kind, key} -> {key, Application.get_env(:symphony_elixir, key)} end)

    on_exit(fn ->
      for {key, value} <- previous do
        if value do
          Application.put_env(:symphony_elixir, key, value)
        else
          Application.delete_env(:symphony_elixir, key)
        end
      end
    end)

    for {kind, key} <- adapters do
      admitted = %{tracker | kind: kind}
      Application.delete_env(:symphony_elixir, key)
      assert {:ok, []} = Tracker.fetch_issues_by_states([], admitted)
      assert {:ok, []} = Tracker.fetch_issues_by_ids([], admitted)

      Application.put_env(:symphony_elixir, key, BoundReadFixture)
      assert {:ok, [%Issue{state: "Bound state"}]} = Tracker.fetch_issues_by_states(["Bound state"], admitted)
      assert {:ok, [%Issue{id: "bound-id"}]} = Tracker.fetch_issues_by_ids(["bound-id"], admitted)
    end
  end

  test "a blank admitted workflow uses the built-in prompt through a later workflow reload", context do
    select_scope(context, "scope-alpha", prompt: "")
    {:ok, %{workflow: admitted}} = WorkflowStore.snapshot()
    select_scope(context, "scope-beta", prompt: "Beta prompt intended only for its own workers.")
    issue = struct!(Issue, issue("Original work"))
    prompt = PromptBuilder.build_prompt(issue, workflow: {:ok, admitted})
    assert prompt =~ issue.identifier
    refute prompt =~ "Beta prompt"
  end

  test "paginated A fetch cannot publish or checkpoint B and exact A content returns after reload and restart", context do
    revision = DateTime.utc_now() |> DateTime.add(2, :second) |> DateTime.to_iso8601()
    scope_a = select_scope(context, "scope-alpha")
    history_path = Path.join(context.root, "history")
    history = start_supervised!({RunHistory, path: history_path})
    issue_a = issue("Alpha record")
    assert {:ok, run_a} = RunHistory.start_run(issue_a)

    board = start_supervised!({OperatorBoard, interval: 60_000})
    assert_receive {:board_page, alpha, "scope-alpha", "scope-alpha-token", nil}, 2_000
    board_page(alpha, [raw_issue(issue_a, "Write alpha plan", revision)])
    assert %{issues: [%{workpad: alpha_workpad}], scope_id: ^scope_a} = ready_board(board, scope_a)
    assert alpha_workpad =~ "Write alpha plan"

    assert [%{text: alpha_checkpoint}] = RunHistory.events(run_a, kind: "checkpoint").events
    assert alpha_checkpoint =~ "Write alpha plan"

    OperatorBoard.refresh(board)
    assert_receive {:board_page, slow_alpha, "scope-alpha", "scope-alpha-token", nil}, 2_000
    %{task: %{ref: stale_reference}} = :sys.get_state(board)

    scope_b = select_scope(context, "scope-beta")
    refute scope_a == scope_b
    board_page(slow_alpha, [raw_issue(issue_a, "Late alpha", revision)], "next-alpha")
    assert_receive {:board_page, next_alpha, "scope-alpha", "scope-alpha-token", "next-alpha"}, 2_000
    board_page(next_alpha, [])
    assert_receive {:board_page, beta, "scope-beta", "scope-beta-token", nil}, 2_000
    assert %{scope_id: ^scope_b, issues: [], updated_at: nil} = OperatorBoard.snapshot_for(scope_b, board)
    assert %{issues: [], scope_id: nil} = OperatorBoard.snapshot_for(scope_a, board)
    send(board, {stale_reference, {:ok, [OperatorBoard.work_item(raw_issue(issue_a, "Late alpha", revision))]}})
    send(board, {:DOWN, stale_reference, :process, slow_alpha, :normal})
    assert %{issues: []} = OperatorBoard.snapshot_for(scope_b, board)

    issue_b = issue("Beta record")
    assert {:ok, run_b} = RunHistory.start_run(issue_b)
    assert {:error, :scope_unavailable} = RunHistory.project_checkpoint(scope_a, issue_a.id, revision, "Planning", "Stale scope")
    assert {:ok, wrong_uuid} = RunHistory.start_run(%{issue_b | id: "another-uuid"})
    assert {:error, :invalid_checkpoint} = RunHistory.project_checkpoint(scope_b, issue_b.id, nil, "Planning", "Invalid revision")

    board_page(beta, [raw_issue(issue_b, "Write beta plan", revision)])
    assert %{issues: [%{workpad: beta_workpad}]} = ready_board(board, scope_b)
    assert beta_workpad =~ "Write beta plan"
    refute beta_workpad =~ "alpha"
    assert [%{text: ^alpha_checkpoint}] = RunHistory.events(run_a, kind: "checkpoint").events
    assert [%{text: beta_checkpoint}] = RunHistory.events(run_b, kind: "checkpoint").events
    assert beta_checkpoint =~ "Write beta plan"
    assert [] = RunHistory.events(wrong_uuid, kind: "checkpoint").events

    assert %{sessions: beta_sessions} = RunHistory.project_sessions(issue_b.identifier, history, scope_b)
    assert Enum.sort(Enum.map(beta_sessions, & &1.id)) == Enum.sort([run_b, wrong_uuid])

    assert %{sessions: [], error: error} = RunHistory.project_sessions(issue_b.identifier, history, scope_a)
    assert is_binary(error)
    assert %{events: []} = RunHistory.project_events([scope_id: scope_a, run_id: run_a], history)
    assert %{events: []} = RunHistory.project_events([scope_id: scope_b, run_id: run_a], history)

    OperatorBoard.refresh(board)
    assert_receive {:board_page, failed_beta, "scope-beta", "scope-beta-token", nil}, 2_000
    send(failed_beta, {:board_response, 400, %{}})
    assert %{issues: [%{workpad: ^beta_workpad}]} = await(fn -> error_board(board, scope_b) end)

    assert :ok = RunHistory.finish(run_a, :interrupted)
    assert :ok = RunHistory.finish(run_b, :completed)
    assert :ok = RunHistory.finish(wrong_uuid, :completed)
    assert ^scope_a = select_scope(context, "scope-alpha")
    assert %{issues: [], updated_at: nil} = OperatorBoard.snapshot_for(scope_a, board)
    assert_receive {:board_page, restored_alpha, "scope-alpha", "scope-alpha-token", nil}, 2_000
    board_page(restored_alpha, [raw_issue(issue_a, "Write alpha plan", revision)])
    assert %{issues: [%{workpad: ^alpha_workpad}]} = ready_board(board, scope_a)

    stop_supervised!(OperatorBoard)
    stop_supervised!(RunHistory)
    history = start_supervised!({RunHistory, path: history_path})
    board = start_supervised!({OperatorBoard, interval: 60_000})
    assert_receive {:board_page, restarted_alpha, "scope-alpha", "scope-alpha-token", nil}, 2_000
    assert %{issues: [], updated_at: nil} = OperatorBoard.snapshot_for(scope_a, board)
    board_page(restarted_alpha, [raw_issue(issue_a, "Write alpha plan", revision)])
    assert %{issues: [%{workpad: ^alpha_workpad}]} = ready_board(board, scope_a)
    assert %{sessions: [%{id: ^run_a, status: "interrupted"}]} = RunHistory.project_sessions(issue_a.identifier, history, scope_a)
    assert %{events: []} = RunHistory.project_events([scope_id: scope_b, run_id: run_b], history)
  end

  test "a scope switch while the Board merges scheduler evidence discards the old refresh", context do
    scope_a = select_scope(context, "scope-alpha")
    board = start_supervised!({OperatorBoard, interval: 60_000})
    assert_receive {:board_page, alpha, "scope-alpha", "scope-alpha-token", nil}, 2_000

    runtime = Process.whereis(Orchestrator)
    assert :ok = :sys.suspend(runtime)

    scope_b =
      try do
        revision = DateTime.to_iso8601(DateTime.utc_now())
        board_page(alpha, [raw_issue(issue("Alpha record"), "Old snapshot", revision)])

        await(fn ->
          {:messages, messages} = Process.info(runtime, :messages)
          if Enum.any?(messages, &match?({:"$gen_call", {^board, _}, :snapshot}, &1)), do: :ready
        end)

        select_scope(context, "scope-beta")
      after
        :sys.resume(runtime)
      end

    assert_receive {:board_page, beta, "scope-beta", "scope-beta-token", nil}, 2_000
    assert %{scope_id: ^scope_b, issues: [], updated_at: nil} = OperatorBoard.snapshot_for(scope_b, board)
    assert %{scope_id: nil, issues: []} = OperatorBoard.snapshot_for(scope_a, board)
    board_page(beta, [])
    assert %{scope_id: ^scope_b, issues: [], error: nil} = ready_board(board, scope_b)
  end

  test "active, blocked and retrying A evidence stays outside B while the legacy projection is preserved", context do
    scope_a = select_scope(context, "scope-alpha")
    issue = struct!(Issue, issue("Alpha record") |> Map.put(:state, "In Progress"))
    name = __MODULE__.ScopedRuntime
    scheduler = start_supervised!({Orchestrator, name: name})

    await(fn ->
      if Orchestrator.snapshot(name, 1_000).polling.next_poll_in_ms > 1_000, do: :ready
    end)

    attempt = running_entry(issue, scope_a)

    :sys.replace_state(scheduler, fn state ->
      %{
        state
        | running: %{issue.id => attempt},
          blocked: %{"blocked-id" => %{scope_id: scope_a, identifier: "MOVED-2", error: "Alpha owner question"}},
          retry_attempts: %{"retry-id" => %{scope_id: scope_a, identifier: "MOVED-3", attempt: 1, due_at_ms: 0, error: "Alpha retry"}},
          codex_totals: %{state.codex_totals | input_tokens: 11, output_tokens: 4, total_tokens: 15},
          codex_rate_limits: %{availability: "Alpha rate data"}
      }
    end)

    assert %{running: [%{attempt_id: "attempt-alpha"}], diagnostics_available: true, counts: counts} =
             factory_payload(name, scope_a)

    assert counts == %{running: 1, blocked: 1, retrying: 1}

    scope_b = select_scope(context, "scope-beta")
    assert Presenter.state_payload(name, 1_000).counts == counts
    send(name, :run_poll_cycle)
    assert %{running: %{"same-issue" => ^attempt}, blocked: blocked, retry_attempts: retries} = :sys.get_state(scheduler)
    assert blocked == %{}
    assert retries == %{}
    refute_receive {:issue_refresh, "scope-beta", _}, 100

    beta_view = factory_payload(name, scope_b)
    assert %{running: [], retrying: [], blocked: [], diagnostics_available: false} = beta_view
    assert %{codex_totals: %{total_tokens: 0}, rate_limits: nil} = beta_view

    assert %{error: %{code: "snapshot_unavailable"}} = factory_payload(name, scope_a)

    public = Presenter.state_payload(name, 1_000)
    assert public.counts == %{running: 1, blocked: 0, retrying: 0}
    assert public.codex_totals.total_tokens == 15
    assert public.rate_limits == %{availability: "Alpha rate data"}
    refute Map.has_key?(public, :scope_id)
    refute Map.has_key?(hd(public.running), :attempt_id)

    assert {:ok, %{requests: %{}, scope_id: ^scope_b}} =
             Orchestrator.operator_control(name, :request_list, %{"expected_scope" => scope_b})

    invalid_reply = %{
      "expected_scope" => scope_b,
      "source" => "browser",
      "address" => %{"issue_id" => issue.id, "project_id" => "scope-alpha"},
      "answer" => "For alpha only"
    }

    for action <- [:request_reply, :request_queue] do
      assert {:error, :scope_unavailable} = Orchestrator.operator_control(name, action, invalid_reply)
    end

    assert ^scope_a = select_scope(context, "scope-alpha")
    assert %{running: [%{attempt_id: "attempt-alpha"}], diagnostics_available: true} = factory_payload(name, scope_a)
  end

  test "an admitted worker keeps A commands, hooks, policy and routing rules across A to B to A", context do
    script = write_app_server(context.root)
    context = %{context | endpoint: context.worker_endpoint}
    {alpha_options, beta_options} = separate_worker_configs(script)
    scope_a = select_scope(context, "worker-alpha", alpha_options)
    {:ok, saved_workflow} = WorkflowStore.snapshot()
    scope_b = select_scope(context, "worker-beta", beta_options)
    assert OperatorScope.observation_id(saved_workflow) == scope_a

    alpha = issue("Alpha workflow issue")
    issue_id = alpha.id

    state =
      OperatorState.default()
      |> OperatorState.instruct(scope_a, issue_id, "Alpha instruction text.")
      |> OperatorState.instruct(scope_b, issue_id, "Beta instruction text.")

    path = OperatorState.path()
    assert :ok = OperatorState.save(path, state)
    assert ^scope_a = select_scope(context, "worker-alpha", alpha_options)
    name = __MODULE__.RawWorker
    history = start_supervised!({RunHistory, path: Path.join(context.root, "history")})
    start_supervised!({Orchestrator, name: name, operator_state_path: path})
    running_alpha = alpha_candidate(alpha)
    respond_with_candidate("worker-alpha", running_alpha)

    workspace = Path.join(context.root, alpha.identifier)
    await_file(workspace, "a-before")
    assert File.exists?(Path.join(workspace, "a-create"))
    assert ^scope_b = select_scope(context, "worker-beta", beta_options)
    refute File.exists?(Path.join(workspace, "a-command"))
    assert ^scope_a = select_scope(context, "worker-alpha", alpha_options)
    assert :ok = File.write(Path.join(workspace, "allow-before"), "")

    first = observe_turn(workspace, 1)
    assert app_prompt(first) =~ "Use alpha workflow for Alpha workflow issue."
    assert app_prompt(first) =~ "Alpha instruction text."
    assert first["approvalPolicy"] == "never"
    assert first["sandboxPolicy"]["type"] == "workspaceWrite"

    assert ^scope_b = select_scope(context, "worker-beta", beta_options)
    send(name, :run_poll_cycle)
    assert %{running: [%{issue_id: ^issue_id}]} = Orchestrator.snapshot(name, 1_000)
    assert :ok = File.write(Path.join(workspace, "allow-turn-1"), "")
    assert_receive {:worker_query, continuation, :ids, "worker-alpha", "worker-alpha-token"}, 2_000
    refute_receive {:worker_query, _, :ids, "worker-beta", _}, 50
    assert ^scope_a = select_scope(context, "worker-alpha", alpha_options)
    send(continuation, {:worker_response, [running_alpha]})

    second = observe_turn(workspace, 2)
    prompt = app_prompt(second)
    assert prompt =~ "Alpha instruction text."
    refute prompt =~ "Beta instruction text."
    assert second["title"] == "MOVED-1: Alpha workflow issue"

    assert ^scope_b = select_scope(context, "worker-beta", beta_options)
    assert :ok = File.write(Path.join(workspace, "allow-turn-2"), "")
    assert_receive {:worker_query, finished, :ids, "worker-alpha", "worker-alpha-token"}, 2_000
    send(finished, {:worker_response, [running_alpha]})

    await_file(workspace, "a-after")

    # The original routing still accepts this A issue. The next turn then
    # rejects the now-inactive scope instead of executing B's settings.
    assert [%{status: "failed"}] =
             await(fn ->
               case RunHistory.sessions(alpha.identifier, history).sessions do
                 [%{status: status}] = sessions when status != "running" -> sessions
                 _ -> nil
               end
             end)

    assert File.exists?(Path.join(workspace, "a-command"))
    refute File.exists?(Path.join(workspace, "raw-turn-3.json"))
    assert_no_beta_effects(workspace)
  end

  test "a changed scope before AppServer rejects launch and runs only the admitted after-run hook", context do
    script = write_app_server(context.root)
    context = %{context | endpoint: context.worker_endpoint}
    {alpha_options, beta_options} = separate_worker_configs(script)
    select_scope(context, "worker-alpha", alpha_options)

    name = __MODULE__.RejectBeforeAppServer
    start_supervised!({Orchestrator, name: name})
    issue = issue("Alpha startup")
    respond_with_candidate("worker-alpha", alpha_candidate(issue))
    workspace = Path.join(context.root, issue.identifier)
    await_file(workspace, "a-before")

    select_scope(context, "worker-beta", beta_options)
    assert :ok = File.write(Path.join(workspace, "allow-before"), "")
    await_file(workspace, "a-after")
    refute File.exists?(Path.join(workspace, "a-command"))
    assert_no_beta_effects(workspace)
  end

  test "a real old worker owns the workspace until it stops and its retired claim cannot strand moved work", context do
    # The fixture serves candidates to the next tracker caller.
    :ok = :sys.suspend(Orchestrator)
    on_exit(fn -> :sys.resume(Orchestrator) end)

    script = write_app_server(context.root)
    context = %{context | endpoint: context.worker_endpoint}
    options = [codex_command: "python3 #{script}", codex_turn_timeout_ms: 5_000]
    scope_a = select_scope(context, "worker-alpha", options)
    scope_b = select_scope(context, "worker-beta", options)
    assert ^scope_a = select_scope(context, "worker-alpha", options)
    issue = issue("Moved work item")
    id = issue.id
    path = OperatorState.path()

    saved =
      OperatorState.default()
      |> OperatorState.instruct(nil, id, "Unscoped historical instruction")
      |> OperatorState.instruct(scope_a, id, "Only alpha sees this.")

    assert :ok = OperatorState.save(path, saved)
    name = __MODULE__.HotClaimRuntime
    scheduler = start_supervised!({Orchestrator, name: name, operator_state_path: path})

    workspace = Path.join(context.root, issue.identifier)
    revision = DateTime.to_iso8601(DateTime.utc_now())
    live_issue = raw_issue(issue, "Continue work", revision) |> put_in(["state", "name"], "In Progress")
    respond_with_candidate("worker-alpha", live_issue)
    alpha_turn = observe_turn(workspace, 1)
    assert app_prompt(alpha_turn) =~ "Only alpha sees this."
    [%{attempt_id: attempt_a, pid: pid_a}] = Map.values(:sys.get_state(scheduler).running)

    assert ^scope_b = select_scope(context, "worker-beta", options)
    send(name, :run_poll_cycle)
    assert_receive {:worker_query, beta_poll, :poll, "worker-beta", "worker-beta-token"}, 2_000
    send(beta_poll, {:worker_response, [live_issue]})
    refute_receive {:worker_query, _, :ids, "worker-beta", _}, 100
    assert Process.alive?(pid_a)
    assert %{running: []} = factory_payload(name, scope_b)

    assert ^scope_a = select_scope(context, "worker-alpha", options)
    stop = %{"id" => id, "attempt_id" => attempt_a, "expected_scope" => scope_a}
    assert {:ok, _} = Orchestrator.operator_control(name, :stop, stop)
    assert {:ok, stored} = OperatorState.load(path)
    hold_a = OperatorState.hold(stored, scope_a, id)
    assert hold_a["scope"] == scope_a
    refute Process.alive?(pid_a)
    File.rm!(Path.join(workspace, "raw-turn-1.json"))

    stale_token = make_ref()
    assert ^scope_b = select_scope(context, "worker-beta", options)
    send(name, :run_poll_cycle)
    respond_with_candidate("worker-beta", live_issue)

    beta_turn = observe_turn(workspace, 1)
    refute app_prompt(beta_turn) =~ "Unscoped historical instruction"
    refute app_prompt(beta_turn) =~ "Only alpha sees this."

    instruction = %{"id" => id, "text" => "Only beta sees this.", "expected_scope" => scope_b}
    assert {:ok, _} = Orchestrator.operator_control(name, :instruction, instruction)
    assert :ok = File.write(Path.join(workspace, "allow-turn-1"), "")
    assert_receive {:worker_query, beta_continue, :ids, "worker-beta", "worker-beta-token"}, 2_000
    send(beta_continue, {:worker_response, [live_issue]})
    beta_second_turn = observe_turn(workspace, 2)
    assert app_prompt(beta_second_turn) =~ "Only beta sees this."

    assert %{running: [%{attempt_id: attempt_b}], blocked: []} = factory_payload(name, scope_b)
    refute attempt_b == attempt_a
    send(name, {:retry_issue, id, stale_token})
    assert %{running: [%{attempt_id: ^attempt_b}]} = factory_payload(name, scope_b)
    assert {:ok, _} = Orchestrator.operator_control(name, :stop, %{"id" => id, "attempt_id" => attempt_b, "expected_scope" => scope_b})

    assert ^scope_a = select_scope(context, "worker-alpha", options)

    assert %{operator: %{holds: %{^id => ^hold_a}, paused: true, instructions: %{^id => "Only alpha sees this."}}} =
             factory_payload(name, scope_a)
  end

  test "a renamed candidate and terminal retry cannot take another worker's workspace", context do
    # The fixture hands each tracker response to the next caller. Only the
    # scheduler under test may poll while it owns the two workspaces.
    :ok = :sys.suspend(Orchestrator)
    on_exit(fn -> :sys.resume(Orchestrator) end)

    script = write_app_server(context.root)
    context = %{context | endpoint: context.worker_endpoint}
    options = [codex_command: "python3 #{script}", codex_turn_timeout_ms: 5_000]
    scope_a = select_scope(context, "worker-alpha", options)
    name = __MODULE__.WorkspaceCollisionRuntime
    scheduler = start_supervised!({Orchestrator, name: name})

    owner = %{id: "alpha-uuid", identifier: "ENG-1", title: "Alpha workspace owner"}
    a_workspace = Path.join(context.root, owner.identifier)
    respond_with_candidate("worker-alpha", live_candidate(owner, 1))
    assert observe_turn(a_workspace, 1)["title"] == "ENG-1: Alpha workspace owner"
    %{running: [%{attempt_id: attempt_a}]} = factory_payload(name, scope_a)

    scope_b = select_scope(context, "worker-beta", options)
    renamed = %{id: "beta-uuid", identifier: "OPS-7", title: "Candidate renamed after poll"}
    independent = %{id: "independent-uuid", identifier: "OPS-9", title: "Independent issue"}
    new_identifier = %{renamed | identifier: "ENG-1"}
    send(name, :run_poll_cycle)

    assert_receive {:worker_query, poll, :poll, "worker-beta", "worker-beta-token"}, 2_000
    send(poll, {:worker_response, [live_candidate(renamed, 1), live_candidate(independent, 2)]})
    assert_receive {:worker_query, conflict, :ids, "worker-beta", "worker-beta-token"}, 2_000
    send(conflict, {:worker_response, [live_candidate(new_identifier, 1)]})
    assert_receive {:worker_query, next, :ids, "worker-beta", "worker-beta-token"}, 2_000
    send(next, {:worker_response, [live_candidate(independent, 2)]})

    beta_turn = observe_turn(Path.join(context.root, independent.identifier), 1)
    assert beta_turn["title"] == "OPS-9: Independent issue"
    assert %{running: [%{issue_identifier: "OPS-9", attempt_id: attempt_b}]} = factory_payload(name, scope_b)
    public = Presenter.state_payload(name, 1_000, attempts: true)
    assert Enum.sort(Enum.map(public.running, & &1.attempt_id)) == Enum.sort([attempt_a, attempt_b])

    old_workspace = Path.join(context.root, renamed.identifier)
    refute File.exists?(old_workspace)
    File.mkdir_p!(old_workspace)
    File.write!(Path.join(old_workspace, "disposable-failed-start"), "")
    preserve = Path.join(a_workspace, "preserve-other-workers-file")
    File.write!(preserve, "alpha")
    schedule_pathless_retry(scheduler, renamed, scope_b, context.root)
    assert_receive {:worker_query, retry, :ids, "worker-beta", "worker-beta-token"}, 2_000
    send(retry, {:worker_response, [live_candidate(renamed, 1)]})
    assert_receive {:worker_query, refreshed_retry, :ids, "worker-beta", "worker-beta-token"}, 2_000
    send(refreshed_retry, {:worker_response, [live_candidate(new_identifier, 1)]})

    %{identifier: "OPS-7", workspace_identifier: "OPS-7", retry_token: next_token} =
      await(fn -> :sys.get_state(scheduler).retry_attempts[renamed.id] end)

    assert ^scope_a = select_scope(context, "worker-alpha", options)
    assert %{running: [%{attempt_id: ^attempt_a}]} = factory_payload(name, scope_a)
    stop_attempt(name, owner.id, scope_a, attempt_a)
    assert ^scope_b = select_scope(context, "worker-beta", options)
    send(scheduler, {:retry_issue, renamed.id, next_token})

    assert_receive {:worker_query, terminal_retry, :ids, "worker-beta", "worker-beta-token"}, 2_000
    terminal = live_candidate(new_identifier, 1) |> put_in(["state", "name"], "Done")
    send(terminal_retry, {:worker_response, [terminal]})
    await(fn -> if not File.exists?(old_workspace), do: :ready end)
    assert File.read!(preserve) == "alpha"
    assert %{running: [%{attempt_id: ^attempt_b}]} = factory_payload(name, scope_b)
    stop_attempt(name, independent.id, scope_b, attempt_b)
  end

  test "an admitted workspace root and scope stay paired across a symlink rebind and restore", context do
    root_a = context.root
    parent = Path.dirname(root_a)
    root_b = Path.join(parent, "other-physical-root")
    configured_root = Path.join(parent, "configured-workspace")
    next_link = Path.join(parent, "next-workspace-link")
    File.mkdir_p!(root_b)
    File.ln_s!(root_a, configured_root)
    write_scope(%{context | root: configured_root}, "scope-alpha", [])

    assert {:ok, %{workspace_root: ^root_a, settings: settings}} = WorkflowStore.workspace_settings()
    assert settings.workspace.root == configured_root
    assert Config.local_workspace_root() == configured_root
    restart_workflow_store(root_a)

    assert {:ok, %{workspace_root: ^root_a, settings: ^settings} = admitted} = WorkflowStore.snapshot()
    assert {:ok, %{root: ^root_a, id: scope_a}} = OperatorScope.current()
    assert OperatorScope.observation_id(%{admitted | workspace_root: nil}) == nil

    File.ln_s!(root_b, next_link)
    File.rename!(next_link, configured_root)

    assert {:error, :workspace_root_restart_required} = WorkflowStore.snapshot()
    assert {:error, :scope_unavailable} = OperatorScope.current()
    assert OperatorScope.observation_id(admitted) == scope_a
    assert {:ok, %{workspace_root: ^root_a, settings: ^settings}} = WorkflowStore.workspace_settings()

    opts = [settings: admitted.settings, workspace_root: admitted.workspace_root]
    assert {:ok, workspace} = Workspace.create_for_issue("ROOT-8", nil, opts)
    assert workspace == Path.join(root_a, "ROOT-8")
    refute File.exists?(Path.join(root_b, "ROOT-8"))

    File.ln_s!(root_a, next_link)
    File.rename!(next_link, configured_root)

    assert {:ok, ^admitted} = WorkflowStore.snapshot()
    assert {:ok, %{root: ^root_a, id: ^scope_a}} = OperatorScope.current()
  end

  test "changing the launched workspace root requires a new launch for private runtime work and stores", context do
    scope_a = select_scope(context, "scope-alpha")
    root_a = WorkflowStore.launch_root()
    assert root_a == context.root
    restart_workflow_store(root_a)
    path_a = OperatorState.path()
    name = __MODULE__.FixedRootRuntime
    start_supervised!({Orchestrator, name: name, operator_state_path: path_a})
    history = start_supervised!({RunHistory, path: Path.join(root_a, "history")})
    issue = issue("Alpha store")
    assert {:ok, run_a} = RunHistory.start_run(issue)
    assert {:ok, _} = Orchestrator.operator_control(name, :pause, %{"expected_scope" => scope_a})
    assert {:ok, raw_a} = File.read(path_a)
    board = start_supervised!({OperatorBoard, interval: 60_000})
    assert_receive {:board_page, alpha, "scope-alpha", "scope-alpha-token", nil}, 2_000
    board_page(alpha, [])
    assert %{scope_id: ^scope_a} = ready_board(board, scope_a)

    root_b = Path.join(root_a, "other-runtime-root")
    changed = %{context | root: root_b}
    write_scope(changed, "scope-beta", [])

    assert {:error, :workspace_root_restart_required} = WorkflowStore.snapshot()
    assert {:stop, :workspace_root_restart_required} = WorkflowStore.init(launch_root: root_a)
    assert {:error, :scope_unavailable} = OperatorScope.current()
    assert %{scope_id: nil, issues: []} = OperatorBoard.snapshot_for(scope_a, board)
    refute_receive {:board_page, _, "scope-beta", _, _}, 100
    assert Config.local_workspace_root() == root_a
    assert Config.settings!().tracker.project_slug == "scope-alpha"
    assert %{error: %{code: "snapshot_unavailable"}} = factory_payload(name, scope_a)
    assert %{counts: %{running: 0}} = Presenter.state_payload(name, 1_000)
    assert {:error, :scope_unavailable} = Orchestrator.operator_control(name, :continue_intake)
    assert {:error, :scope_unavailable} = Orchestrator.operator_control(name, :instruction, %{"id" => issue.id, "text" => "Wrong root"})
    assert {:error, :workspace_root_restart_required} = Orchestrator.decision_reservation(name, :acquire, issue.id)
    assert %{sessions: [], error: error} = RunHistory.project_sessions(issue.identifier, history, scope_a)
    assert is_binary(error)
    stamp = DateTime.utc_now() |> DateTime.add(1, :second) |> DateTime.to_iso8601()
    assert {:error, :scope_unavailable} = RunHistory.project_checkpoint(scope_a, issue.id, stamp, "Plan", "Wrong root")
    send(name, :run_poll_cycle)
    assert %{running: []} = Orchestrator.snapshot(name, 1_000)
    assert File.read!(path_a) == raw_a
    refute File.exists?(root_b)
    assert [%{id: ^run_a}] = RunHistory.sessions(issue.identifier, history).sessions
    assert :ok = RunHistory.finish(run_a, :interrupted)

    stop_supervised!(OperatorBoard)
    stop_supervised!(WorkflowStore)

    cycle = Path.join(root_a, "cyclic-root")
    File.ln_s!(cycle, cycle)
    write_scope(%{context | root: cycle}, "scope-beta", [])
    assert WorkflowStore.launch_root() == :unavailable
    assert {:ok, %{workspace_root: nil} = unavailable} = WorkflowStore.snapshot()
    assert OperatorScope.observation_id(unavailable) == nil
    assert {:error, :workspace_root_unavailable} = WorkflowStore.workspace_settings()

    write_scope(changed, "scope-beta", [])
    assert WorkflowStore.launch_root() == root_b
    assert Config.local_workspace_root() == root_b
    assert {:ok, %{settings: %{tracker: %{project_slug: "scope-beta"}}}} = WorkflowStore.snapshot()
    start_supervised!({WorkflowStore, launch_root: root_b})
    assert File.dir?(root_b)
    {:ok, scope_b} = OperatorScope.current()
    refute scope_b.id == scope_a
    assert Config.local_workspace_root() == root_b
    assert RunHistory.project_sessions(issue.identifier, history, scope_b.id).sessions == []
    stop_supervised!(Orchestrator)
    stop_supervised!(RunHistory)

    history_b = start_supervised!({RunHistory, path: Path.join(root_b, "history")})
    start_supervised!({Orchestrator, name: name})
    assert {:ok, run_b} = RunHistory.start_run(%{issue | title: "Beta store"})
    assert {:ok, _} = Orchestrator.operator_control(name, :pause, %{"expected_scope" => scope_b.id})
    assert [%{id: ^run_b}] = RunHistory.project_sessions(issue.identifier, history_b, scope_b.id).sessions
    assert File.read!(path_a) == raw_a
  end

  defp separate_worker_configs(script) do
    alpha = [
      codex_command: "python3 #{script}",
      codex_approval_policy: "never",
      codex_turn_timeout_ms: 5_000,
      max_turns: 3,
      tracker_required_labels: ["alpha"],
      hook_after_create: "touch a-create",
      hook_before_run: "touch a-before; while [ ! -f allow-before ]; do sleep 0.02; done",
      hook_after_run: "touch a-after",
      prompt: "Use alpha workflow for {{ issue.title }}."
    ]

    beta = [
      codex_command: "touch b-command; exit 91",
      codex_approval_policy: "on-request",
      codex_thread_sandbox: "read-only",
      codex_stall_timeout_ms: 1,
      max_turns: 1,
      tracker_active_states: ["Todo"],
      tracker_terminal_states: ["In Progress"],
      tracker_required_labels: ["beta"],
      hook_after_create: "touch b-create",
      hook_before_run: "touch b-before",
      hook_after_run: "touch b-after",
      prompt: "Use beta workflow for {{ issue.title }}."
    ]

    {alpha, beta}
  end

  defp schedule_pathless_retry(scheduler, issue, scope, root) do
    token = make_ref()

    entry = %{
      attempt: 1,
      retry_token: token,
      identifier: issue.identifier,
      scope_id: scope,
      workspace_path: nil,
      worker_settings: [settings: Config.settings!(), workspace_root: root]
    }

    :sys.replace_state(scheduler, &put_in(&1.retry_attempts[issue.id], entry))
    send(scheduler, {:retry_issue, issue.id, token})
  end

  defp stop_attempt(server, issue_id, scope_id, attempt_id) do
    params = %{"id" => issue_id, "expected_scope" => scope_id, "attempt_id" => attempt_id}
    assert {:ok, _} = Orchestrator.operator_control(server, :stop, params)
  end

  defp live_candidate(issue, priority) do
    revision = DateTime.to_iso8601(DateTime.utc_now())

    issue
    |> raw_issue("Continue work", revision)
    |> put_in(["state", "name"], "In Progress")
    |> Map.put("priority", priority)
  end

  defp alpha_candidate(issue) do
    revision = DateTime.utc_now() |> DateTime.to_iso8601()

    issue
    |> raw_issue("Continue alpha work", revision)
    |> put_in(["state", "name"], "In Progress")
    |> Map.put("labels", %{"nodes" => [%{"name" => "alpha"}]})
  end

  defp await_file(workspace, name), do: await(fn -> if File.exists?(Path.join(workspace, name)), do: :ready end)

  defp assert_no_beta_effects(workspace) do
    for marker <- ~w(b-create b-before b-command b-after), do: refute(File.exists?(Path.join(workspace, marker)))
  end

  defp respond_with_candidate(slug, issue) do
    token = slug <> "-token"
    assert_receive {:worker_query, poll, :poll, ^slug, ^token}, 2_000
    send(poll, {:worker_response, [issue]})
    assert_receive {:worker_query, dispatch, :ids, ^slug, ^token}, 2_000
    send(dispatch, {:worker_response, [issue]})
  end

  defp app_prompt(turn), do: turn["input"] |> hd() |> Map.fetch!("text")

  defp restart_workflow_store(root) do
    parent = SymphonyElixir.Supervisor
    assert :ok = Supervisor.terminate_child(parent, WorkflowStore)
    on_exit(fn -> {:ok, _} = Supervisor.restart_child(parent, WorkflowStore) end)
    start_supervised!({WorkflowStore, launch_root: root})
  end

  defp write_app_server(root) do
    script = Path.join(root, "raw-app-server.py")

    File.write!(script, """
    import json
    from pathlib import Path
    import sys
    import time

    def emit(message):
        print(json.dumps(message), flush=True)

    def response(request, result):
        emit({"id": request["id"], "result": result})

    Path("a-command").touch()
    turns = 0
    for line in sys.stdin:
        request = json.loads(line)
        method = request.get("method")
        if method == "initialize":
            response(request, {"userAgent": "fixture/0.0.0"})
        elif method == "thread/start":
            response(request, {"thread": {"id": "raw-thread"}})
        elif method == "turn/start":
            turns += 1
            turn = f"raw-turn-{turns}"
            response(request, {"turn": {"id": turn}})
            temporary = Path(f"raw-turn-{turns}.tmp")
            temporary.write_text(json.dumps(request["params"]))
            temporary.rename(f"raw-turn-{turns}.json")
            deadline = time.monotonic() + 5
            while not Path(f"allow-turn-{turns}").exists():
                if time.monotonic() > deadline:
                    sys.exit(1)
                time.sleep(0.01)
            emit({"method": "turn/completed", "params": {
                "threadId": "raw-thread", "turn": {"id": turn, "status": "completed"}
            }})
    """)

    script
  end

  defp observe_turn(workspace, number) do
    path = Path.join(workspace, "raw-turn-#{number}.json")

    await(fn ->
      case File.read(path) do
        {:ok, content} -> Jason.decode!(content)
        {:error, :enoent} -> nil
      end
    end)
  end

  defp select_scope(context, slug, overrides \\ []) do
    write_scope(context, slug, overrides)
    {:ok, scope} = OperatorScope.current()
    scope.id
  end

  defp write_scope(context, slug, overrides) do
    options = [
      workspace_root: context.root,
      tracker_endpoint: context.endpoint,
      tracker_project_slug: slug,
      tracker_api_token: slug <> "-token",
      server_host: "127.0.0.1",
      server_port: 0
    ]

    write_workflow_file!(Workflow.workflow_file_path(), Keyword.merge(options, overrides))
  end

  defp issue(title), do: %{id: "same-issue", identifier: "MOVED-1", title: title}

  defp raw_issue(issue, next_action, revision) do
    body = "## Symphony Workpad\n- Stage: Planning\n- Next action: " <> next_action

    %{
      "id" => issue.id,
      "identifier" => issue.identifier,
      "title" => issue.title,
      "updatedAt" => revision,
      "state" => %{"name" => "Todo", "type" => "unstarted"},
      "comments" => %{"nodes" => [%{"id" => "stable-workpad", "body" => body, "updatedAt" => revision}]}
    }
  end

  defp board_page(request, nodes, cursor \\ nil) do
    send(request, {:board_response, 200, LinearFixture.collection(nodes, cursor)})
  end

  defp ready_board(board, scope) do
    await(fn ->
      view = OperatorBoard.snapshot_for(scope, board)
      if view.updated_at != nil and not view.refreshing, do: view
    end)
  end

  defp error_board(board, scope) do
    view = OperatorBoard.snapshot_for(scope, board)
    if view.error && not view.refreshing, do: view
  end

  defp await(fun, attempts \\ 150)
  defp await(_fun, 0), do: flunk("timed out waiting for project refresh")

  defp await(fun, attempts) do
    case fun.() do
      nil ->
        Process.sleep(10)
        await(fun, attempts - 1)

      result ->
        result
    end
  end

  defp factory_payload(name, scope), do: Presenter.state_payload(name, 1_000, factory: true, operator: true, scope_id: scope)

  defp running_entry(issue, scope) do
    %{
      issue: issue,
      identifier: issue.identifier,
      attempt_id: "attempt-alpha",
      scope_id: scope,
      pid: self(),
      ref: make_ref(),
      started_at: DateTime.utc_now(),
      session_id: nil,
      codex_app_server_pid: nil,
      codex_input_tokens: 0,
      codex_output_tokens: 0,
      codex_total_tokens: 0,
      last_codex_timestamp: nil,
      last_codex_message: "Alpha native observation",
      last_codex_event: nil
    }
  end
end
