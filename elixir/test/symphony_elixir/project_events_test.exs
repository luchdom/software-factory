defmodule SymphonyElixir.ProjectEventsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{PathSafety, RunHistory}

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-project-events-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {:ok, root} = PathSafety.canonicalize(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "pages ordered public events across runs with a cursor bound to query and project", %{root: root} do
    first = start_history(root, FirstHistory)
    other = start_history(root, OtherHistory)
    {:ok, a} = RunHistory.start_run(%{id: "fixture-a", identifier: "A-1"}, [], first)
    {:ok, b} = RunHistory.start_run(%{id: "fixture-b", identifier: "A-2"}, [], first)
    {:ok, foreign} = RunHistory.start_run(%{id: "foreign", identifier: "A-1"}, [], other)
    at = ~U[2026-11-18 15:00:00Z]

    assert :ok = RunHistory.record(a, message("Release comparison A", at), first)
    assert :ok = RunHistory.record(b, message("Release comparison B", at), first)
    assert :ok = RunHistory.record(foreign, message("Secret fixture from other project", at), other)
    query = [kind: "message", search: "RELEASE", limit: 1]
    assert %{events: [newer], cursor: cursor, error: nil} = RunHistory.project_events(query, first)
    assert byte_size(cursor) > 0
    assert newer.run_id == max(a, b)
    assert :ok = RunHistory.record(a, message("Release comparison C", DateTime.add(at, 5)), first)

    assert %{events: [older], cursor: nil, error: nil} = RunHistory.project_events([{:cursor, cursor} | query], first)
    assert older.run_id == min(a, b)
    assert newer.id == older.id
    assert %{events: [], error: reason} = RunHistory.project_events([{:cursor, cursor} | query], other)
    assert reason =~ "no longer available"
    assert %{events: [], error: reason} = RunHistory.project_events([cursor: cursor, search: "different", kind: "message"], first)
    assert reason =~ "no longer available"
    assert %{events: [], error: invalid_reason} = RunHistory.project_events([cursor: "invalid"], first)
    assert invalid_reason =~ "no longer available"

    assert %{events: [^older], cursor: asc} = RunHistory.project_events([sort: :oldest, kind: "message", limit: 1], first)
    assert %{events: [^newer]} = RunHistory.project_events([sort: :oldest, kind: "message", limit: 1, cursor: asc], first)
    assert %{events: [found]} = RunHistory.project_events([issue: "A-1", run_id: a, event_id: newer.id], first)
    assert found.issue_identifier == "A-1"
    assert %{events: [], error: reason} = RunHistory.project_events([issue: "A-1", run_id: b], first)
    assert reason =~ "no longer retained"
    assert %{events: [], error: reason} = RunHistory.project_events([], UnavailableHistory)
    assert reason =~ "unavailable"
  end

  test "exposes partial retention without inventing events for an unretained run", %{root: root} do
    history = start_history(root, TrimmedHistory, max_events: 2, max_runs: 2)
    {:ok, run} = RunHistory.start_run(%{id: "trimmed", identifier: "A-1"}, [], history)
    for i <- 1..4, do: RunHistory.record(run, message("Observation #{i}", ~U[2026-11-18 15:00:00Z]), history)

    assert %{events: [%{text: "Observation 4"}, %{text: "Observation 3"}], retention_gap: true} =
             RunHistory.project_events([kind: "message", limit: 10_000], history)

    assert %{events: [], retention_gap: true} = RunHistory.project_events([kind: "error", limit: -1], history)
  end

  test "keeps legacy events with malformed clock values inspectable and refuses malformed cursors", %{root: root} do
    history = start_history(root, LegacyHistory)
    {:ok, run} = RunHistory.start_run(%{id: "legacy", identifier: "A-1"}, [], history)

    :sys.replace_state(history, fn state ->
      update_in(state.runs[run].events, &Enum.map(&1, fn entry -> %{entry | at: "Legacy clock unavailable"} end))
    end)

    assert %{events: [%{at: "Legacy clock unavailable"}]} = RunHistory.project_events([limit: :default], history)
    assert %{events: [], error: reason} = RunHistory.project_events([cursor: %{run: run}], history)
    assert reason =~ "no longer available"
  end

  defp start_history(root, name, opts \\ []) do
    identity = inspect(name)
    scope = fn -> {:ok, %{id: identity, kind: :raw, root: root}} end
    args = [name: name, path: Path.join(root, identity), scope_resolver: scope] ++ opts
    start_supervised!(Supervisor.child_spec({RunHistory, args}, id: name))
  end

  defp message(text, at) do
    %{event: :notification, timestamp: at, payload: %{"method" => "item/completed", "params" => %{"item" => %{"type" => "agentMessage", "text" => text}}}}
  end
end
