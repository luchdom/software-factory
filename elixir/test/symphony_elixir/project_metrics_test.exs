defmodule SymphonyElixir.ProjectMetricsTest do
  use ExUnit.Case

  alias SymphonyElixir.{PathSafety, ProjectMetrics, RunHistory, WorkflowStore}

  @base ~U[2026-11-18 00:00:00Z]
  @next_midnight ~U[2026-11-19 00:00:00Z]

  setup do
    {:ok, root} = PathSafety.canonicalize(Path.join(System.tmp_dir!(), "symphony-metrics-#{System.unique_integer([:positive])}"))
    clock = start_supervised!({Agent, fn -> @base end})
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, path: Path.join([root, ".symphony", "project-metrics.json"]), clock: clock}
  end

  test "only authorized, distinct counter scopes accumulate, and a decrease keeps the last accepted high water", context do
    server = start_metrics(context)
    assert :ok = start(server, "one", @base)
    assert :ok = ProjectMetrics.bind_thread("one", "root", :fresh, @base, server)
    assert :ok = sample(server, "one", "root", {70, 30}, @base)
    assert :ok = sample(server, "one", "root", {70, 30}, @base)
    assert :ok = sample(server, "one", "root", {8, 2}, @base)
    assert :ok = sample(server, "one", "root", {20, 10}, @base)
    assert :ok = sample(server, "one", "root", {68, 35}, @base)
    assert %{input_tokens: 70, output_tokens: 30, coverage: :partial} = row(server, "2026-11-18")

    assert {:error, :unknown_thread} = sample(server, "one", "unrelated", {400, 0}, @base)
    assert {:error, :invalid_thread} = ProjectMetrics.bind_thread("one", "", :fresh, @base, server)
    assert {:error, :invalid_thread} = ProjectMetrics.bind_thread("one", {"root", ""}, :fresh, @base, server)
    assert {:error, :unknown_attempt} = sample(server, "missing", "root", {900, 0}, @base)
    assert :ok = ProjectMetrics.bind_thread("one", "root", :fresh, @base, server)
    assert :ok = sample(server, "one", "root", {70, 30}, @base)

    fresh = {"root", "proven-new-counter"}
    assert :ok = ProjectMetrics.bind_thread("one", fresh, :fresh, @base, server)
    assert :ok = sample(server, "one", fresh, {8, 2}, @base)
    assert :ok = sample(server, "one", fresh, {20, 10}, @base)
    assert {:error, :stale_observation} = sample(server, "one", "root", {3_000, 0}, @base)
    assert {:error, :stale_observation} = ProjectMetrics.bind_thread("one", "root", :fresh, @base, server)
    assert %{input_tokens: 90, output_tokens: 40} = row(server, "2026-11-18")

    for child <- ["same-role-child-a", "same-role-child-b"] do
      assert :ok = ProjectMetrics.bind_thread("one", child, :fresh, @base, server)
      assert :ok = sample(server, "one", child, {2, 3}, @base)
      assert :ok = sample(server, "one", child, {2, 3}, @base)
    end

    assert %{input_tokens: 94, output_tokens: 46} = row(server, "2026-11-18")
    assert :ok = ProjectMetrics.finish_attempt("one", :completed, @base, server)
    assert :ok = start(server, "replacement", @base)
    assert {:error, :closed_attempt} = sample(server, "one", "root", {5_000, 5_000}, @base)
    assert {:error, :stale_observation} = ProjectMetrics.bind_thread("replacement", "root", :fresh, @base, server)
    assert {:error, :thread_already_bound} = ProjectMetrics.bind_thread("replacement", fresh, :fresh, @base, server)
    assert %{input_tokens: 94, output_tokens: 46, completed: 1} = row(server, "2026-11-18")
  end

  test "silence, unsupported usage, missing baselines and unrecognized updates keep a fully elapsed date partial", context do
    server = start_metrics(context)
    assert :ok = start(server, "one", @base)
    assert :ok = ProjectMetrics.bind_thread("one", "resumed", :continued, @base, server)
    assert :ok = sample(server, "one", "resumed", {100, 50}, @base, :continued)
    assert %{input_tokens: nil, output_tokens: nil, coverage: :partial} = row(server, "2026-11-18")
    assert :ok = ProjectMetrics.gap("one", @base, server)
    assert :ok = sample(server, "one", "resumed", {110, 55}, @base, :continued)
    assert :ok = ProjectMetrics.bind_thread("one", "unsupported", :unsupported, @base, server)
    assert :ok = ProjectMetrics.bind_thread("one", "silent", :fresh, @base, server)
    assert {:error, :unsupported_usage} = sample(server, "one", "unsupported", {100, 50}, @base, :unsupported)

    assert {:error, :invalid_usage} =
             ProjectMetrics.observe("one", "resumed", :continued, %{"inputTokens" => 9_000, "totalTokens" => 20_000}, @base, server)

    assert :ok = ProjectMetrics.finish_attempt("one", :interrupted, @base, server)
    set_clock(context, @next_midnight)
    assert :ok = ProjectMetrics.checkpoint(server)
    assert %{input_tokens: 10, output_tokens: 5, interrupted: 1, coverage: :partial} = row(server, "2026-11-18")
  end

  test "same-thread continuation reuses the baseline across attempts and a live collector restart", context do
    server = start_metrics(context)
    assert :ok = start(server, "one", @base)
    assert :ok = ProjectMetrics.bind_thread("one", "thread", :fresh, @base, server)
    assert :ok = sample(server, "one", "thread", {60, 40}, @base)
    assert {:error, :stale_observation} = ProjectMetrics.bind_thread("one", {"thread", "other-counter"}, :continued, @base, server)
    assert :ok = start(server, "other-issue-run", @base, %{issue_id: "different-issue"})
    assert {:error, :thread_already_bound} = ProjectMetrics.bind_thread("other-issue-run", "thread", :continued, @base, server)
    assert :ok = ProjectMetrics.finish_attempt("other-issue-run", :failed, @base, server)
    assert :ok = ProjectMetrics.finish_attempt("one", :completed, @base, server)
    assert :ok = start(server, "two", @base)
    assert :ok = ProjectMetrics.bind_thread("two", "thread", :continued, @base, server)
    assert :ok = sample(server, "two", "thread", {65, 55}, @base, :continued)
    stop_supervised!(ProjectMetrics)

    set_clock(context, @next_midnight)
    restarted = start_metrics(context)
    assert :ok = ProjectMetrics.bind_thread("two", "thread", :continued, @next_midnight, restarted)
    assert :ok = sample(restarted, "two", "thread", {80, 70}, @next_midnight, :continued)
    assert %{input_tokens: 65, output_tokens: 55, coverage: :partial} = row(restarted, "2026-11-18")
    assert %{input_tokens: 15, output_tokens: 15, coverage: :partial} = row(restarted, "2026-11-19")
    assert ProjectMetrics.window(7, restarted).undated_interruptions == []
  end

  test "tokens use UTC receipt dates, including a delayed first total that spans midnight", context do
    server = start_metrics(context)
    set_clock(context, ~U[2026-11-18 23:58:00Z])
    assert :ok = start(server, "one", ProjectMetrics.now(server))
    assert :ok = ProjectMetrics.bind_thread("one", "thread", :fresh, ProjectMetrics.now(server), server)

    set_clock(context, ~U[2026-11-19 00:01:00Z])
    local_receipt = %{~U[2026-11-18 21:01:00Z] | utc_offset: -10_800, time_zone: "America/Sao_Paulo", zone_abbr: "-03"}
    assert :ok = sample(server, "one", "thread", {5, 3}, local_receipt)
    assert {:error, :stale_observation} = sample(server, "one", "thread", {9, 9}, ~U[2026-11-18 23:59:00Z])
    assert %{input_tokens: nil, coverage: :partial} = row(server, "2026-11-18")
    assert %{input_tokens: 5, output_tokens: 3, coverage: :partial} = row(server, "2026-11-19")
  end

  test "idle checkpoints distinguish complete zero, partial and missing UTC dates, including an older-escript gap", context do
    set_clock(context, ~U[2026-11-17 20:00:00Z])
    server = start_metrics(context)
    assert %{health: :ok, collection_started_at: collection_started} = ProjectMetrics.health(server)
    assert same_time?(collection_started, ProjectMetrics.now(server))

    set_clock(context, @next_midnight)
    assert :ok = ProjectMetrics.checkpoint(server)
    assert %{input_tokens: nil, completed: nil, coverage: :missing} = row(server, "2026-11-16")
    assert %{input_tokens: nil, completed: 0, coverage: :partial} = row(server, "2026-11-17")
    assert %{input_tokens: 0, output_tokens: 0, completed: 0, coverage: :complete} = row(server, "2026-11-18")
    assert %{input_tokens: nil, coverage: :partial} = row(server, "2026-11-19")

    unchanged = File.read!(context.path)
    stop_supervised!(ProjectMetrics)
    set_clock(context, ~U[2026-11-26 00:05:00Z])
    assert File.read!(context.path) == unchanged
    resumed = start_metrics(context)
    assert ProjectMetrics.window(7, resumed).totals.input_tokens == nil
    assert ProjectMetrics.window(14, resumed).totals.input_tokens == 0
    assert %{coverage: :complete} = row(resumed, "2026-11-18")
    assert %{coverage: :missing} = row(resumed, "2026-11-22")
    assert %{coverage: :partial} = row(resumed, "2026-11-26")
    assert ProjectMetrics.health(resumed).collection_started_at == collection_started
  end

  test "60 dated outcomes remain independent of the 50 retained history runs and always use original attempt elapsed times", context do
    server = start_metrics(context)
    history_path = Path.join(context.root, "history")
    history = start_supervised!({RunHistory, [name: nil, path: history_path]})
    issue = %{id: "common-issue", identifier: "METRICS-1", title: "Runtime attempt"}

    for duration <- 1..60 do
      start_at = ProjectMetrics.now(server)
      finish_at = DateTime.add(start_at, duration, :second)
      id = "attempt-#{duration}"

      outcome =
        cond do
          duration <= 40 -> :completed
          duration <= 55 -> :failed
          true -> :interrupted
        end

      assert :ok = start(server, id, start_at, %{issue_id: issue.id})
      assert {:ok, history_id} = RunHistory.start_run(issue, [], history)
      set_clock(context, finish_at)
      assert :ok = ProjectMetrics.finish_attempt(id, outcome, finish_at, server)
      assert :ok = RunHistory.finish(history_id, outcome, history)
    end

    assert length(RunHistory.sessions(issue.identifier, history).sessions) == 50

    for days <- [7, 14] do
      window = ProjectMetrics.window(days, server)
      assert length(window.days) == days
      assert %{completed: 40, failed: 15, interrupted: 5} = List.last(window.days)
      assert %{completed: 40, failed: 15, interrupted: 5, finished: 60, median_duration_seconds: 30.5} = window.totals
      assert window.totals.success_rate == 40 / 60
    end

    other = start_metrics(context, id: :other_project, project_id: "neighbor", path: Path.join([context.root, "neighbor", "project-metrics.json"]))
    assert ProjectMetrics.window(14, other).totals.finished == 0
    assert row(other, "2026-11-18").input_tokens == nil
    assert {:error, :wrong_project} = start(other, "unrelated", ProjectMetrics.now(other))
  end

  test "restart across midnight keeps known finishes on the original day and shows unknown finishes separately", context do
    server = start_metrics(context)
    set_clock(context, ~U[2026-11-18 23:57:00Z])
    assert :ok = start(server, "unsettled", ProjectMetrics.now(server), %{issue_id: "unsettled-issue"})
    assert :ok = ProjectMetrics.bind_thread("unsettled", "unknown-prior-counter", :continued, ProjectMetrics.now(server), server)
    assert :ok = start(server, "known", ProjectMetrics.now(server))
    set_clock(context, ~U[2026-11-18 23:58:00Z])
    assert :ok = ProjectMetrics.activity("unsettled", ProjectMetrics.now(server), server)
    set_clock(context, ~U[2026-11-18 23:59:00Z])
    assert :ok = ProjectMetrics.finish_attempt("known", :completed, ProjectMetrics.now(server), server)
    assert :ok = ProjectMetrics.finish_attempt("known", :failed, ProjectMetrics.now(server), server)
    stop_supervised!(ProjectMetrics)

    set_clock(context, ~U[2026-11-19 00:05:00Z])
    restarted = start_metrics(context, session_id: "next-runtime")
    assert %{completed: 1, interrupted: 0, coverage: :partial} = row(restarted, "2026-11-18")
    assert %{completed: 0, interrupted: 0, coverage: :partial} = row(restarted, "2026-11-19")
    assert %{finished: 1, median_duration_seconds: 120.0, success_rate: 1.0} = ProjectMetrics.window(7, restarted).totals
    assert [%{last_activity_at: last, recovered_at: recovered}] = ProjectMetrics.window(7, restarted).undated_interruptions
    assert same_time?(last, ~U[2026-11-18 23:58:00Z])
    assert same_time?(recovered, ~U[2026-11-19 00:05:00Z])
    assert {:error, :closed_attempt} = ProjectMetrics.activity("unsettled", ProjectMetrics.now(restarted), restarted)

    stop_supervised!(ProjectMetrics)
    resumed = start_metrics(context, session_id: "another-runtime")
    assert [%{last_activity_at: ^last, recovered_at: ^recovered}] = ProjectMetrics.window(7, resumed).undated_interruptions

    assert :ok = ProjectMetrics.finish_attempt("unsettled", :interrupted, ~U[2026-11-18 23:58:30Z], resumed)
    assert %{interrupted: 1} = row(resumed, "2026-11-18")
    assert %{finished: 2, median_duration_seconds: 105.0, success_rate: 0.5} = ProjectMetrics.window(7, resumed).totals
    assert ProjectMetrics.window(7, resumed).undated_interruptions == []
  end

  test "validates stale timestamps and attempt identity before changing the snapshot", context do
    server = start_metrics(context)
    assert {:error, :invalid_timestamp} = start(server, "one", "invalid")
    assert {:error, :invalid_timestamp} = start(server, "one", @next_midnight)
    assert {:error, :invalid_attempt} = start(server, "", @base)
    assert {:error, :invalid_attempt} = start(server, "one", @base, %{worker_pid: :invalid})
    assert {:error, :unknown_attempt} = ProjectMetrics.finish_attempt("unknown", :completed, @base, server)
    assert :ok = start(server, "one", @base)
    assert :ok = start(server, "one", @base)
    assert {:error, :invalid_attempt} = start(server, "one", @base, %{issue_id: "different"})
    assert {:error, :stale_observation} = ProjectMetrics.activity("one", DateTime.add(@base, -1), server)
    assert {:error, :stale_observation} = ProjectMetrics.finish_attempt("one", :completed, DateTime.add(@base, -1), server)
    assert {:error, :invalid_observation} = ProjectMetrics.finish_attempt("one", :unsupported, @base, server)
    assert :ok = start(server, "replacement", @base)
    assert {:error, :closed_attempt} = ProjectMetrics.bind_thread("one", "late", :fresh, @base, server)
    assert [_retired] = ProjectMetrics.window(7, server).undated_interruptions
    assert ProjectMetrics.window(7, server).totals.finished == 0
  end

  test "an idle checkpoint recovers a lost worker while the collector is still running", context do
    server = start_metrics(context)

    {worker, ref} =
      spawn_monitor(fn ->
        receive do
          :exit -> :ok
        end
      end)

    assert :ok = start(server, "worker-lost", @base, %{worker_pid: worker})
    assert :ok = ProjectMetrics.checkpoint(server)
    assert ProjectMetrics.window(7, server).undated_interruptions == []

    send(worker, :exit)
    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}
    set_clock(context, DateTime.add(@base, 10))
    assert :ok = ProjectMetrics.checkpoint(server)
    assert [%{last_activity_at: last}] = ProjectMetrics.window(7, server).undated_interruptions
    assert same_time?(last, @base)

    assert :ok = ProjectMetrics.finish_attempt("worker-lost", :completed, DateTime.add(@base, 5), server)
    window = ProjectMetrics.window(7, server)
    assert window.undated_interruptions == []
    assert %{completed: 1, finished: 1, median_duration_seconds: 5.0} = window.totals
  end

  test "failed writes keep confirmed values and retry the original counter and finish together after midnight", context do
    server = start_metrics(context)
    set_clock(context, ~U[2026-11-18 23:58:00Z])
    assert :ok = start(server, "one", ProjectMetrics.now(server))
    assert :ok = ProjectMetrics.bind_thread("one", "root", :fresh, ProjectMetrics.now(server), server)
    assert :ok = sample(server, "one", "root", {100, 0}, ProjectMetrics.now(server))
    cutoff = ProjectMetrics.health(server).coverage_through
    directory = Path.dirname(context.path)
    stored = File.read!(context.path)
    backup = directory <> "-backup"
    File.rename!(directory, backup)
    File.write!(directory, "unwritable metrics directory fixture")

    set_clock(context, ~U[2026-11-18 23:59:00Z])
    assert {:error, :write_failed} = sample(server, "one", "root", {130, 0}, ProjectMetrics.now(server))
    assert {:error, :write_failed} = ProjectMetrics.finish_attempt("one", :completed, ProjectMetrics.now(server), server)
    assert {:error, :closed_attempt} = sample(server, "one", "root", {200, 0}, ProjectMetrics.now(server))
    assert %{health: :degraded, code: :write_failed, coverage_through: ^cutoff} = ProjectMetrics.health(server)
    assert %{input_tokens: 100, output_tokens: 0, completed: 0} = row(server, "2026-11-18")
    assert File.read!(Path.join(backup, Path.basename(context.path))) == stored

    File.rm!(directory)
    File.rename!(backup, directory)
    set_clock(context, ~U[2026-11-19 00:05:00Z])
    assert :ok = ProjectMetrics.finish_attempt("one", :interrupted, ProjectMetrics.now(server), server)
    assert %{health: :ok, code: nil, coverage_through: now} = ProjectMetrics.health(server)
    assert same_time?(now, ProjectMetrics.now(server))
    assert %{input_tokens: 130, output_tokens: 0, completed: 1, coverage: :partial} = row(server, "2026-11-18")
    assert %{input_tokens: nil, completed: 0, coverage: :partial} = row(server, "2026-11-19")
    assert %{finished: 1, median_duration_seconds: 60.0} = ProjectMetrics.window(7, server).totals

    after_retry = File.read!(context.path)
    assert :ok = ProjectMetrics.finish_attempt("one", :completed, ProjectMetrics.now(server), server)
    assert File.read!(context.path) == after_retry
    assert Bitwise.band(File.stat!(directory).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(context.path).mode, 0o777) == 0o600
    assert File.ls!(directory) == [Path.basename(context.path)]
  end

  test "a lost pending finish becomes undated, and a replacement never accepts the previous worker's usage", context do
    server = start_metrics(context)
    set_clock(context, ~U[2026-11-18 23:59:00Z])
    assert :ok = start(server, "old", ProjectMetrics.now(server))
    assert :ok = ProjectMetrics.bind_thread("old", "old-root", :fresh, ProjectMetrics.now(server), server)
    assert :ok = sample(server, "old", "old-root", {7, 3}, ProjectMetrics.now(server))
    directory = Path.dirname(context.path)
    backup = directory <> "-backup"
    File.rename!(directory, backup)
    File.write!(directory, "blocked")
    assert {:error, :write_failed} = ProjectMetrics.finish_attempt("old", :completed, ProjectMetrics.now(server), server)
    stop_supervised!(ProjectMetrics)
    File.rm!(directory)
    File.rename!(backup, directory)

    set_clock(context, @next_midnight)
    restarted = start_metrics(context, session_id: "restarted")
    assert :ok = start(restarted, "new", ProjectMetrics.now(restarted))
    assert :ok = ProjectMetrics.bind_thread("new", "new-root", :fresh, ProjectMetrics.now(restarted), restarted)
    assert {:error, :closed_attempt} = sample(restarted, "old", "old-root", {800, 500}, ProjectMetrics.now(restarted))
    assert {:error, :unknown_thread} = sample(restarted, "new", "old-root", {800, 500}, ProjectMetrics.now(restarted))
    assert %{input_tokens: 7, output_tokens: 3, completed: 0} = row(restarted, "2026-11-18")
    assert %{finished: 0, median_duration_seconds: nil} = ProjectMetrics.window(7, restarted).totals
    assert [_one_recovered_attempt] = ProjectMetrics.window(7, restarted).undated_interruptions
  end

  test "checkpoint reload validates profile, version, records, and private path permissions", context do
    server = start_metrics(context)
    assert :ok = start(server, "old", @base)
    assert :ok = ProjectMetrics.bind_thread("old", "thread", :fresh, @base, server)
    snapshot = File.read!(context.path)
    data = Jason.decode!(snapshot)
    [{thread, stream}] = Map.to_list(data["streams"])
    [{day, initial_row}] = Map.to_list(data["days"])
    malformed_sample = stream |> Map.delete("mode") |> Map.put("other", "fresh")
    stop_supervised!(ProjectMetrics)

    for invalid <- [
          %{data | "version" => 2},
          %{data | "project_id" => "neighbor"},
          put_in(data, ["attempts", "old", "last_activity_at"], "yesterday"),
          put_in(data, ["attempts", "old", "owner"], "not-a-pid"),
          put_in(data, ["attempts", "old", "owner"], %{}),
          put_in(data, ["attempts", "old", "recovered_at"], "unexpected"),
          put_in(data, ["attempts", "old"], %{}),
          put_in(data, ["days", "non-date"], %{}),
          put_in(data, ["days", "invalid-date"], initial_row),
          put_in(data, ["days", day, "output_tokens"], "invalid"),
          put_in(data, ["streams", thread, "total"], "invalid"),
          put_in(data, ["streams", thread], malformed_sample),
          put_in(data, ["streams", "unexpected"], %{"attempt_id" => "unrelated"})
        ] do
      content = Jason.encode!(invalid)
      File.write!(context.path, content)
      rejected = start_metrics(context)
      assert load_failed?(rejected)
      assert {:error, :load_failed} = start(rejected, "new", @base)
      assert File.read!(context.path) == content
      stop_supervised!(ProjectMetrics)
    end

    File.write!(context.path, snapshot)
    File.chmod!(context.path, 0o644)
    assert context |> start_metrics() |> load_failed?()
    stop_supervised!(ProjectMetrics)

    outside = context.path <> ".outside"
    File.rename!(context.path, outside)
    File.chmod!(outside, 0o600)
    File.ln_s!(outside, context.path)
    assert context |> start_metrics() |> load_failed?()
    assert File.read!(outside) == snapshot
  end

  test "collector pins the configured project and advances idle coverage on a scheduled checkpoint", context do
    original = :sys.get_state(WorkflowStore)
    on_exit(fn -> :sys.replace_state(WorkflowStore, fn _ -> original end) end)

    :sys.replace_state(WorkflowStore, fn state ->
      %{state | settings: %{state.settings | project: %{"id" => "fixture", "state_root" => context.root}}}
    end)

    clock = fn -> Agent.get(context.clock, & &1) end
    server = start_supervised!({ProjectMetrics, [name: nil, clock: clock, pulse_ms: 60_000]})
    assert File.regular?(context.path)
    assert Jason.decode!(File.read!(context.path))["project_id"] == "fixture"

    :sys.replace_state(WorkflowStore, fn state ->
      %{state | settings: %{state.settings | project: %{"id" => "unrelated", "state_root" => context.root}}}
    end)

    set_clock(context, @next_midnight)
    send(server, :checkpoint)
    assert %{input_tokens: 0, output_tokens: 0, coverage: :complete} = row(server, "2026-11-18")
    assert :ok = start(server, "bound", @next_midnight)
    assert {:error, :wrong_project} = start(server, "unrelated", @next_midnight, %{project_id: "unrelated"})
  end

  test "redacted health distinguishes a raw runtime and an unavailable collector", _context do
    raw = start_supervised!({ProjectMetrics, [name: nil, pulse_ms: nil]})
    assert %{health: :unavailable, code: :unbound_project, collection_started_at: nil, coverage_through: nil} == ProjectMetrics.health(raw)
    assert %{health: :unavailable, code: :collector_unavailable} = ProjectMetrics.health(:not_a_running_collector)
    assert {:error, :unbound_project} = start(raw, "raw", @base)
    assert {:error, :unbound_project} = ProjectMetrics.checkpoint(raw)
    assert {:error, :collector_unavailable} = ProjectMetrics.checkpoint(:not_a_running_collector)
    assert length(ProjectMetrics.window(7).days) == 7
    assert %{totals: %{input_tokens: nil, output_tokens: nil}, days: days} = ProjectMetrics.window(7, :not_a_running_collector)
    assert Enum.all?(days, &(&1.coverage == :missing))
  end

  defp start_metrics(context, opts \\ []) do
    options = [name: nil, path: context.path, project_id: "fixture", clock: fn -> Agent.get(context.clock, & &1) end, pulse_ms: nil]
    {id, opts} = Keyword.pop(opts, :id, ProjectMetrics)
    start_supervised!(Supervisor.child_spec({ProjectMetrics, Keyword.merge(options, opts)}, id: id))
  end

  defp start(server, id, at, extra \\ %{}) do
    ProjectMetrics.start_attempt(Map.merge(%{id: id, project_id: "fixture", issue_id: "issue"}, extra), at, server)
  end

  defp sample(server, id, thread, {input, output}, at, baseline \\ :fresh) do
    total = %{"inputTokens" => input, "outputTokens" => output, "cachedInputTokens" => 9_000, "reasoningOutputTokens" => 5_000, "totalTokens" => 999}
    ProjectMetrics.observe(id, thread, baseline, total, at, server)
  end

  defp set_clock(context, at), do: Agent.update(context.clock, fn _ -> at end)
  defp row(server, date), do: Enum.find(ProjectMetrics.window(14, server).days, &(&1.date == date))

  defp same_time?(string, time) do
    {:ok, date, 0} = DateTime.from_iso8601(string)
    DateTime.compare(date, time) == :eq
  end

  defp load_failed?(server), do: match?(%{health: :degraded, code: :load_failed, collection_started_at: nil, coverage_through: nil}, ProjectMetrics.health(server))
end
