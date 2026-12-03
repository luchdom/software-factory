defmodule SymphonyElixir.BoardQueueTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{BoardQueue, OperatorBoard, OperatorScope}

  @item %{id: "issue-1", identifier: "FACT-1", revision: "2026-11-23T12:00:00Z"}
  @scope %{tracker_project: "factory-board"}
  @todo %{"id" => "todo-id", "name" => "Todo", "type" => "unstarted"}
  @tracker %{terminal_states: ["Done", "Archived"]}

  defmodule LinearFixture do
    import Plug.Conn

    def init(fixture), do: fixture

    def call(conn, fixture) do
      {:ok, body, conn} = read_body(conn)
      %{"query" => query, "variables" => vars} = Jason.decode!(body)
      result = Agent.get_and_update(fixture, fn state -> respond(query, vars, state) end)
      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(result))
    end

    defp respond("mutation SymphonyBoardMoveToTodo" <> _, vars, state) do
      updated = %{state | issue: Map.put(state.issue, "state", state.todo), writes: [vars | state.writes]}
      {%{"data" => %{"issueUpdate" => %{"success" => true}}}, updated}
    end

    defp respond("query SymphonyBoardMoveIssue" <> _, %{"id" => id}, %{issue: %{"id" => id} = issue} = state),
      do: {%{"data" => %{"issue" => issue}}, state}

    defp respond("query SymphonyLinearPoll" <> _, _vars, state),
      do: {%{"data" => %{"issues" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}}}}, state}
  end

  test "scoped browser move uses the real scheduler and a single state-only Linear write" do
    fixture = start_supervised!({Agent, fn -> %{issue: issue(), todo: @todo, writes: []} end})
    listener = start_supervised!({Bandit, plug: {LinearFixture, fixture}, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    root = Path.dirname(Workflow.workflow_file_path())

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_endpoint: "http://127.0.0.1:#{port}/graphql",
      tracker_project_slug: @scope.tracker_project,
      workspace_root: root,
      poll_interval_ms: 600_000
    )

    server = start_supervised!({Orchestrator, name: __MODULE__.Runtime, operator_state_path: Path.join(root, "operator.json")})
    {:ok, %{id: scope}} = OperatorScope.current()
    assert {:ok, _} = Orchestrator.operator_control(server, :pause)
    request = {:board_move_to_todo, scope, @item}

    assert {:error, :scope_unavailable} = GenServer.call(server, {:board_move_to_todo, "stale", @item})
    :sys.replace_state(server, &%{&1 | claimed: MapSet.new([@item.id])})
    assert {:error, :board_issue_blocked} = GenServer.call(server, request)
    :sys.replace_state(server, &%{&1 | claimed: MapSet.new()})
    assert Agent.get(fixture, & &1.writes) == []

    assert :ok = GenServer.call(server, request)
    assert {:error, :stale_target} = GenServer.call(server, request)
    assert Agent.get(fixture, & &1.writes) == [%{"id" => @item.id, "state" => @todo["id"]}]
    assert Orchestrator.snapshot(server, 1_000).operator.paused
  end

  test "all sources of admission evidence must be complete and free of blockers" do
    raw = issue()
    assert BoardQueue.names(nil) == {"Backlog", "Todo"}
    assert BoardQueue.names(%{"delivery_policy" => %{"states" => %{"backlog" => "Ideas", "todo" => "Ready"}}}) == {"Ideas", "Ready"}
    assert BoardQueue.blocker(raw, "", @tracker.terminal_states) == nil
    assert BoardQueue.blocker(raw, "## Symphony Workpad\n- Decision status: waiting for owner", []) == :owner
    assert BoardQueue.blocker(raw, "## Symphony Workpad\n### Blocker\nNeeds a prerequisite.", []) == :checkpoint
    assert BoardQueue.blocker(put_in(raw["labels"], page([%{"name" => "do-not-start"}])), "", []) == :label

    for key <- ["labels", "comments", "inverseRelations"] do
      assert BoardQueue.blocker(put_in(raw[key]["pageInfo"]["hasNextPage"], true), "", []) == :incomplete
    end

    for relation <- [%{"type" => "blocks"}, relation("Todo", "unstarted")] do
      assert BoardQueue.blocker(put_in(raw["inverseRelations"], page([relation])), "", []) == :dependency
    end

    cleared = [relation("Done", "completed"), relation("Archived", "started"), %{"type" => "related"}]
    assert BoardQueue.blocker(put_in(raw["inverseRelations"], page(cleared)), "", @tracker.terminal_states) == nil
    assert BoardQueue.blocker(raw, OperatorBoard.board_workpad(raw), []) == nil
  end

  test "stale, foreign, blocked and ambiguous targets never write" do
    base = issue()

    cases = [
      {put_in(base["project"]["slugId"], "other-board"), :board_unavailable},
      {put_in(base["updatedAt"], "newer"), :stale_target},
      {put_in(base["comments"]["pageInfo"]["hasNextPage"], true), :board_issue_blocked},
      {put_in(base["team"]["states"]["nodes"], [@todo, %{@todo | "id" => "other-todo"}]), :todo_state_unavailable}
    ]

    for {row, error} <- cases do
      assert {:error, ^error} = move(fn "query" <> _, _vars -> response(row) end)
    end

    assert {:error, :board_unavailable} =
             move(fn "query" <> _, _vars -> {:ok, %{"data" => %{"issue" => base}, "errors" => [%{}]}} end)

    assert {:error, :scope_unavailable} = move(fn _, _ -> flunk("No provider call allowed") end, fn -> false end)

    revoked = fn ->
      Process.put(:board_scope_read, true) != true
    end

    assert {:error, :scope_unavailable} = move(fn "query" <> _, _vars -> response(base) end, revoked)
  end

  test "lost response is reconciled once and unverified state stays uncertain" do
    base = issue()
    owner = self()

    for {after_write, expected} <- [{put_in(base["state"], @todo), :ok}, {base, {:error, :board_move_unconfirmed}}] do
      replies = start_supervised!({Agent, fn -> [base, after_write] end}, id: make_ref())

      query = fn
        "query" <> _, %{"id" => _} ->
          Agent.get_and_update(replies, fn [next | rest] -> {response(next), rest} end)

        "mutation" <> _, vars ->
          send(owner, {:write, vars})
          {:error, :timeout}
      end

      assert move(query) == expected
      assert_received {:write, %{"id" => "issue-1", "state" => "todo-id"}}
      refute_received {:write, _}
    end
  end

  defp move(query, current? \\ fn -> true end),
    do: BoardQueue.move(@item, @scope, @tracker, nil, query: query, current?: current?)

  defp response(row), do: {:ok, %{"data" => %{"issue" => row}}}
  defp page(nodes), do: %{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => false}}
  defp relation(name, type), do: %{"type" => "blocks", "issue" => %{"state" => %{"name" => name, "type" => type}}}

  defp issue do
    %{
      "id" => @item.id,
      "identifier" => @item.identifier,
      "updatedAt" => @item.revision,
      "project" => %{"slugId" => @scope.tracker_project},
      "state" => %{"id" => "backlog-id", "name" => "Backlog", "type" => "backlog"},
      "team" => %{"id" => "factory-team", "states" => page([@todo])},
      "labels" => page([]),
      "inverseRelations" => page([]),
      "comments" => page([])
    }
  end
end
