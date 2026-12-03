defmodule SymphonyElixir.RunHistoryTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{PathSafety, RunHistory}

  setup do
    {:ok, root} = PathSafety.canonicalize(Path.join(System.tmp_dir!(), "symphony-history-#{System.unique_integer([:positive])}"))
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, path: Path.join(root, "history")}
  end

  test "completed sessions and event pagination survive a process restart with private files", context do
    history = start_history(context)
    {:ok, id} = RunHistory.start_run(issue(), [], history)
    assert :ok = RunHistory.record(id, %{event: :session_started, session_id: "thread-turn-123"}, history)
    assert :ok = RunHistory.record(id, message("Plan accepted; implementation is next."), history)
    assert :ok = RunHistory.finish(id, :completed, history)

    assert %{sessions: [session], error: nil} = RunHistory.sessions("DEMO-178", history)
    assert session.status == "completed"
    assert session.session_id == "thread-turn-123"
    assert session.event_count == 4
    assert session.finished_at
    assert %{events: [last, earlier], next_before: cursor} = RunHistory.events(id, [limit: 2], history)
    assert last.title == "Run finished"
    assert earlier.text == "Plan accepted; implementation is next."
    assert cursor == earlier.id
    assert %{events: [_, first], next_before: nil} = RunHistory.events(id, [limit: 2, before: cursor], history)
    assert first.title == "Run started"

    assert Bitwise.band(File.stat!(context.path).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(Path.join(context.path, id <> ".json")).mode, 0o777) == 0o600

    stop_supervised!(RunHistory)
    restarted = start_history(context)
    assert RunHistory.sessions("DEMO-178", restarted).sessions == [session]
    assert RunHistory.events(id, [], restarted).events == RunHistory.events(id, [limit: 200], restarted).events
    assert RunHistory.sessions("DEMO-179", restarted).sessions == []
    assert RunHistory.events("../../outside", [], restarted).events == []
  end

  test "a designated attempt keeps its frozen occurrence open as unreported after restart", context do
    history = start_history(context)
    id = SymphonyElixir.WorkflowReporting.id()
    assert {:ok, ^id} = RunHistory.start_run(issue(), [attempt_id: id], history)
    assert {:error, :invalid_issue} = RunHistory.start_run(issue(), [attempt_id: id], history)
    assert {:error, :invalid_issue} = RunHistory.start_run(issue(), [attempt_id: "../invalid"], history)
    assert :ok = RunHistory.record_workflow(id, nil, nil, history)

    stage = %{id: "plan", label: "Planning", team: ["coordinator"]}
    role = %{id: "coordinator", label: "Coordinator", group: "Delivery", color: "teal", description: "Coordinates work", output: "Plan"}
    occurrence = %{id: "occurrence", stage_id: "plan", entered_at: "2026-11-18T23:59:55Z", finished_at: nil, outcome: nil}
    view = %{version: 1, stages: [stage], roles: [role], coordinator_id: "root", current_occurrence_id: occurrence.id, occurrences: [occurrence], agents: [], waits: []}
    assert :ok = RunHistory.record_workflow(id, view, {"Stage entered", "Planning"}, history)
    assert :ok = RunHistory.record(id, notification("item/completed", %{"type" => "agentMessage", "phase" => "final_answer"}), history)
    assert [%{title: "Agent result", text: ""}] = RunHistory.events(id, [kind: "message"], history).events
    assert :ok = RunHistory.finish(id, :interrupted, history)
    assert {:error, :run_unavailable} = RunHistory.record_workflow(id, view, nil, history)

    stop_supervised!(RunHistory)
    restarted = start_history(context)
    assert [%{id: ^id, status: "interrupted", workflow: saved}] = RunHistory.sessions("DEMO-178", restarted).sessions
    assert saved == %{view | current_occurrence_id: nil}
    assert [%{title: "Stage entered", text: "Planning"}] = RunHistory.events(id, [kind: "checkpoint"], restarted).events
  end

  test "reasoning, streaming deltas, raw output and arguments are never retained", context do
    history = start_history(context)
    {:ok, id} = RunHistory.start_run(issue(), [], history)

    for update <- [
          notification("item/completed", %{"type" => "reasoning", "text" => "private-reasoning-fixture"}),
          notification("item/completed", %{"type" => "agentMessage", "channel" => "analysis", "text" => "private-analysis-fixture"}),
          %{event: :notification, payload: %{"method" => "item/agentMessage/delta", "params" => %{"delta" => "stream-secret-fixture"}}},
          %{event: :malformed, payload: "raw-secret-fixture"}
        ] do
      assert :ok = RunHistory.record(id, update, history)
    end

    command = %{"type" => "commandExecution", "command" => "npm test --password secret-argument-fixture", "status" => "completed", "exitCode" => 1, "aggregatedOutput" => "raw-output-secret-fixture"}
    assert :ok = RunHistory.record(id, notification("item/completed", command), history)
    tool = %{"type" => "mcpToolCall", "tool" => "linear_get_issue", "status" => "completed", "arguments" => %{"token" => "tool-secret-fixture"}, "result" => "private-tool-result-fixture"}
    assert :ok = RunHistory.record(id, notification("item/completed", tool), history)
    assert %{events: [tool_event, command_event]} = RunHistory.events(id, [kind: "tool"], history) |> include_command(id, history)
    assert tool_event.text == "linear_get_issue"
    assert command_event.text == "npm test · exit 1"

    stored = File.read!(Path.join(context.path, id <> ".json"))
    refute stored =~ "fixture"
    assert RunHistory.sessions("DEMO-178", history).sessions |> hd() |> Map.fetch!(:event_count) == 3
  end

  test "public updates redact credential formats and credential-bearing lines", context do
    history = start_history(context)
    {:ok, id} = RunHistory.start_run(issue(), [], history)

    public =
      "Work continues.\nAPI_KEY=do-not-store-fixture\nAuthorization: Bearer do-not-store-bearer\npassword: do-not-store-password\nBot 123456789:abcdefghijklmnopqrstuvwxyz_123456\nKey sk-abcdefghijklmnopqrs\n-----BEGIN PRIVATE KEY-----\ndo-not-store-private-key\n-----END PRIVATE KEY-----\nNext: QA."

    RunHistory.record(id, message(public), history)
    [entry] = RunHistory.events(id, [kind: "message"], history).events
    assert entry.text =~ "Work continues."
    assert entry.text =~ "Next: QA."
    assert entry.text =~ "[credential"
    refute entry.text =~ "do-not-store"
    refute entry.text =~ "abcdefghijklmnopqrstuvwxyz"
    refute entry.text =~ "sk-"
    stored = File.read!(Path.join(context.path, id <> ".json"))
    refute stored =~ "do-not-store"
  end

  test "bounded retention reports dropped events and applies filter before pagination", context do
    history = start_history(context, max_events: 4, max_runs: 2)
    {:ok, id} = RunHistory.start_run(issue(), [], history)
    for number <- 1..5, do: RunHistory.record(id, message("Update #{number}"), history)
    assert %{events: [fifth, fourth], next_before: cursor, truncated: true} = RunHistory.events(id, [kind: "message", limit: 2], history)
    assert fifth.text == "Update 5"
    assert fourth.text == "Update 4"
    assert %{events: [third, second], next_before: nil, truncated: true} = RunHistory.events(id, [kind: "message", limit: 2, before: cursor], history)
    assert third.text == "Update 3"
    assert second.text == "Update 2"
    assert hd(RunHistory.sessions("DEMO-178", history).sessions).dropped_events == 2
    RunHistory.finish(id, :completed, history)
    {:ok, second_id} = RunHistory.start_run(issue(), [], history)
    RunHistory.finish(second_id, :completed, history)
    {:ok, third_id} = RunHistory.start_run(issue(), [], history)
    assert Enum.map(RunHistory.sessions("DEMO-178", history).sessions, & &1.id) == [third_id, second_id]
    refute File.exists?(Path.join(context.path, id <> ".json"))
  end

  test "shell wrappers retain safe actions and specialist roles without exposing arguments", context do
    history = start_history(context)
    {:ok, id} = RunHistory.start_run(issue(), [], history)

    for command <- ["/bin/zsh -lc 'npm run test:e2e --token secret-value'", "/bin/bash -lc \"node scripts/workspace.mjs e2e\"", "mix test", "dotnet test --password value"] do
      RunHistory.record(id, notification("item/completed", %{"type" => "commandExecution", "command" => command, "exitCode" => 0}), history)
    end

    texts = RunHistory.events(id, [kind: "command"], history).events |> Enum.map(& &1.text)
    assert texts == ["dotnet test · exit 0", "mix test · exit 0", "node scripts/workspace.mjs e2e · exit 0", "npm run test:e2e · exit 0"]
    RunHistory.record(id, notification("item/started", %{"type" => "collabAgentToolCall", "agentType" => "product-manager", "tool" => "spawnAgent", "prompt" => "private prompt"}), history)
    assert [%{text: "product-manager · spawnAgent"}] = RunHistory.events(id, [kind: "checkpoint"], history).events
    refute File.read!(Path.join(context.path, id <> ".json")) =~ "private prompt"
  end

  test "long Unicode updates have a visible byte bound and malformed notifications are harmless", context do
    history = start_history(context)
    {:ok, id} = RunHistory.start_run(issue(), [], history)
    RunHistory.record(id, message(String.duplicate("🍏", 2_000)), history)
    [entry] = RunHistory.events(id, [kind: "message"], history).events
    assert String.valid?(entry.text)
    assert byte_size(entry.text) <= 4_000
    assert entry.text =~ "[text shortened]"
    assert :ok = RunHistory.record(id, %{event: :tool_call_completed, payload: %{"params" => nil}}, history)
    assert :ok = RunHistory.record(id, %{event: :notification, payload: nil}, history)
    RunHistory.record(id, message(String.duplicate("\x01\\\n\t\r\"", 1_000)), history)
    RunHistory.finish(id, :completed, history)
    stop_supervised!(RunHistory)
    restarted = start_history(context)
    assert RunHistory.sessions("DEMO-178", restarted).error == nil
    [escaped | _] = RunHistory.events(id, [kind: "message"], restarted).events
    assert byte_size(escaped.text) <= 4_000
    refute escaped.text =~ "\x01"
  end

  test "current sub-agent activity records only explicit lifecycle and a safe agent path", context do
    history = start_history(context)
    {:ok, id} = RunHistory.start_run(issue(), [], history)

    item = %{
      "type" => "subAgentActivity",
      "agentThreadId" => "thread-specialist",
      "agentPath" => "/root/pm_queue",
      "kind" => "started",
      "model" => "fixture-model",
      "reasoningEffort" => "high",
      "prompt" => "private-prompt-fixture",
      "result" => "private-result-fixture"
    }

    assert :ok = RunHistory.record(id, notification("item/started", item), history)
    assert :ok = RunHistory.record(id, notification("item/completed", %{item | "kind" => "completed"}), history)
    [finished, started] = RunHistory.events(id, [kind: "checkpoint"], history).events
    assert %{title: "Specialist completed", text: "/root/pm_queue", status: "completed"} = finished
    assert %{title: "Specialist started", text: "/root/pm_queue", status: "started"} = started
    stored = File.read!(Path.join(context.path, id <> ".json"))
    refute stored =~ "private-prompt-fixture"
    refute stored =~ "private-result-fixture"
    refute stored =~ "fixture-model"
    refute stored =~ "product-manager"
  end

  test "worker termination and runtime restart identify interrupted runs while history-only restart reattaches", context do
    history = start_history(context)

    owner =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    {:ok, id} = RunHistory.start_run(issue(), [owner: owner], history)
    Process.exit(owner, :kill)
    assert_status(history, id, "interrupted")
    {:ok, second_id} = RunHistory.start_run(issue(), [], history)
    stop_supervised!(RunHistory)
    restarted = start_history(context)
    assert_status(restarted, second_id, "running")
    assert RunHistory.events(second_id, [], restarted).events |> hd() |> Map.fetch!(:title) == "History reconnected"
    assert :ok = RunHistory.record(second_id, message("Still working"), restarted)
    assert [%{text: "Still working"}] = RunHistory.events(second_id, [kind: "message"], restarted).events
    stop_supervised!(RunHistory)
    new_runtime = start_history(context, instance_id: "different-runtime-fixture")
    assert_status(new_runtime, second_id, "interrupted")
    assert RunHistory.events(second_id, [], new_runtime).events |> hd() |> Map.fetch!(:title) == "Run interrupted"
  end

  test "fresh active workpad revisions record stage changes once and never backfill old checkpoints", context do
    history = start_history(context)
    {:ok, id} = RunHistory.start_run(issue(), [], history)
    old = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.to_iso8601()
    first = DateTime.utc_now() |> DateTime.to_iso8601()
    second = DateTime.utc_now() |> DateTime.add(1, :second) |> DateTime.to_iso8601()
    assert :ok = RunHistory.checkpoint("DEMO-178", old, "Old plan", "Historical decision", history)
    assert :ok = RunHistory.checkpoint("DEMO-178", first, "Plan accepted", "Start implementation", history)
    assert :ok = RunHistory.checkpoint("DEMO-178", first, "Duplicate", "Duplicate", history)
    assert :ok = RunHistory.checkpoint("DEMO-178", second, "QA", "Run browser tests", history)
    assert :ok = RunHistory.checkpoint("DEMO-179", second, "Other issue", "No run", history)
    [latest, earlier] = RunHistory.events(id, [kind: "checkpoint"], history).events
    assert latest.text == "Stage: QA\nNext: Run browser tests"
    assert earlier.text == "Stage: Plan accepted\nNext: Start implementation"
    stop_supervised!(RunHistory)
    restarted = start_history(context)
    assert :ok = RunHistory.checkpoint("DEMO-178", second, "Duplicate after restart", "Duplicate", restarted)
    assert length(RunHistory.events(id, [kind: "checkpoint"], restarted).events) == 2
    RunHistory.finish(id, :completed, restarted)
    assert :ok = RunHistory.checkpoint("DEMO-178", second, "Closed", "No active run", restarted)
    assert length(RunHistory.events(id, [kind: "checkpoint"], restarted).events) == 2
  end

  test "storage corruption is explicit and does not crash callers", context do
    File.mkdir_p!(context.path)
    corrupt = Path.join(context.path, String.duplicate("a", 24) <> ".json")
    File.write!(corrupt, "{invalid}")
    File.chmod!(corrupt, 0o600)
    history = start_history(context)
    assert %{sessions: [], error: error, retention: %{max_runs: 50}} = RunHistory.sessions("DEMO-178", history)
    assert error =~ "unreadable"
    assert {:error, :history_unavailable} = RunHistory.start_run(issue(), [], history)
    assert RunHistory.events("missing", [], history).error =~ "unreadable"
    assert {:error, :history_unavailable} = RunHistory.start_run(issue(), [], :missing_history_fixture)
    assert RunHistory.sessions("DEMO-178", :missing_history_fixture).error =~ "unavailable"
  end

  test "a replaced history directory cannot redirect writes outside its root", context do
    history = start_history(context)
    {:ok, id} = RunHistory.start_run(issue(), [], history)
    outside = Path.join(context.root, "outside")
    File.mkdir_p!(outside)
    File.rm_rf!(context.path)
    File.ln_s!(outside, context.path)
    assert {:error, :history_write_failed} = RunHistory.record(id, message("Do not redirect"), history)
    assert File.ls!(outside) == []
    assert RunHistory.sessions("DEMO-178", history).error =~ "could not be saved"
    File.rm!(context.path)
    File.mkdir_p!(context.path)
    assert :ok = RunHistory.record(id, message("Storage repaired"), history)
    assert RunHistory.sessions("DEMO-178", history).error == nil
    assert hd(RunHistory.events(id, [], history).events).title == "History recording resumed"
    assert {:ok, _new_id} = RunHistory.start_run(issue(), [], history)
  end

  defmodule NoonCalendar do
    def day_rollover_relative_to_midnight_utc, do: {1, 2}
    defdelegate datetime_to_string(y, m, d, h, min, s, us, tz, abbr, utc, std), to: Calendar.ISO
  end

  test "an incompatible calendar timestamp is rejected before it is saved", context do
    history = start_history(context)
    {:ok, id} = RunHistory.start_run(issue(), [], history)
    timestamp = %{~U[2026-01-01 12:00:00Z] | calendar: NoonCalendar}
    assert {:error, :invalid_history_event} = RunHistory.record(id, %{event: :turn_completed, timestamp: timestamp}, history)
    assert [%{title: "Run started"}] = RunHistory.events(id, [], history).events
  end

  test "a history directory that is unavailable at startup or removed during a write fails closed", context do
    File.write!(context.path, "unexpected file")
    history = start_history(context)
    assert %{sessions: [], error: "Session history could not be loaded safely."} = RunHistory.sessions("DEMO-178", history)
    assert {:error, :history_unavailable} = RunHistory.start_run(issue(), [], history)
    stop_supervised!(RunHistory)
    File.rm!(context.path)

    history = start_history(context)
    File.rmdir!(context.path)
    File.write!(context.path, "unexpected file")
    assert {:error, :history_write_failed} = RunHistory.start_run(issue(), [], history)
    assert %{sessions: [], error: error} = RunHistory.sessions("DEMO-178", history)
    assert error =~ "could not be saved"
    assert File.read!(context.path) == "unexpected file"
  end

  test "restart interrupts ownerless runs, skips unrelated files, and reports malformed saved events", context do
    history = start_history(context)
    ids = for _ <- 1..4, do: elem(RunHistory.start_run(issue(), [], history), 1)
    stop_supervised!(RunHistory)
    [missing, invalid, bad_record, bad_event] = ids
    File.write!(Path.join(context.path, "README"), "unrelated")

    for {id, patch} <- [
          {missing, &Map.put(&1, "owner_pid", nil)},
          {invalid, &Map.put(&1, "owner_pid", "<0.999999999999999999.0>")},
          {bad_record, fn _ -> [] end},
          {bad_event, &Map.put(&1, "events", [nil])}
        ] do
      path = Path.join(context.path, id <> ".json")
      File.write!(path, path |> File.read!() |> Jason.decode!() |> patch.() |> Jason.encode!())
    end

    restarted = start_history(context)
    %{sessions: sessions, error: error} = RunHistory.sessions("DEMO-178", restarted)
    assert error =~ "unreadable"
    assert Enum.sort(Enum.map(sessions, & &1.id)) == Enum.sort([missing, invalid])
    assert Enum.all?(sessions, &(&1.status == "interrupted"))
    assert File.read!(Path.join(context.path, "README")) == "unrelated"
  end

  test "only public command labels, recognized specialist roles and file lifecycle appear in history", context do
    history = start_history(context)
    {:ok, id} = RunHistory.start_run(issue(), [], history)

    for {command, label} <- [
          {nil, "Command"},
          {" ", "Command"},
          {"git secret-operation arg", "git"},
          {"npm run private-deploy secret-arg", "npm run"},
          {"/usr/bin/make secret-target", "make"},
          {"/bin/sh -c mix test --secret", "mix test"}
        ] do
      RunHistory.record(id, notification("item/completed", %{"type" => "commandExecution", "command" => command}), history)
      assert [%{text: ^label}] = RunHistory.events(id, [kind: "command", limit: 1], history).events
    end

    for thread <- [%{"agentRole" => "auditor"}, %{}, %{"agentRole" => "private-role"}] do
      RunHistory.record(id, %{event: :notification, payload: %{"method" => "thread/started", "params" => %{"thread" => thread}}}, history)
    end

    RunHistory.record(id, notification("item/completed", %{"type" => "fileChange", "changes" => ["sensitive-file"]}), history)

    assert [%{title: "File change completed", text: ""}, %{title: "Specialist session started", text: "auditor"}] =
             RunHistory.events(id, [kind: "checkpoint"], history).events

    RunHistory.record(id, %{event: :tool_call_failed, payload: %{"params" => %{"name" => "linear_get_issue", "token" => "secret-arg"}}}, history)
    assert [%{title: "Tool failed", text: "linear_get_issue"}] = RunHistory.events(id, [kind: "tool"], history).events
    saved = File.read!(Path.join(context.path, id <> ".json"))
    for hidden <- ["secret-arg", "sensitive-file", "private-role", "private-deploy"], do: refute(saved =~ hidden)
  end

  defp start_history(context, opts \\ []) do
    start_supervised!({RunHistory, Keyword.merge([path: context.path, name: nil], opts)})
  end

  defp issue, do: %{id: "issue-uuid-178", identifier: "DEMO-178", title: "Public website"}
  defp message(text), do: notification("item/completed", %{"type" => "agentMessage", "text" => text, "channel" => "commentary"})
  defp notification(method, item), do: %{event: :notification, payload: %{"method" => method, "params" => %{"item" => item}}}

  defp include_command(%{events: [tool]}, id, history) do
    %{events: [command]} = RunHistory.events(id, [kind: "command"], history)
    %{events: [tool, command]}
  end

  defp assert_status(history, id, expected, attempts \\ 30) do
    session = Enum.find(RunHistory.sessions("DEMO-178", history).sessions, &(&1.id == id))

    if session.status == expected or attempts == 0 do
      assert session.status == expected
    else
      Process.sleep(5)
      assert_status(history, id, expected, attempts - 1)
    end
  end
end

defmodule SymphonyElixir.RunHistoryAgentRunnerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{PathSafety, RunHistory}

  setup do
    {:ok, root} = PathSafety.canonicalize(Path.join(System.tmp_dir!(), "symphony-history-runner-#{System.unique_integer([:positive])}"))
    File.mkdir_p!(root)
    history = start_supervised!({RunHistory, path: Path.join(root, "history")})
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, history: history}
  end

  test "unknown runs, malformed checkpoints, and stale owner notifications cannot change saved history", context do
    assert :ignore = RunHistory.start_link()
    history = context.history
    assert {:error, :invalid_issue} = RunHistory.start_run(%{})
    assert {:error, :invalid_issue} = RunHistory.start_run(%{id: "bad", identifier: "../bad"})
    assert {:ok, id} = RunHistory.start_run(%{id: "177", identifier: "DEMO-178"})
    assert :ok = RunHistory.record(id, %{event: :session_started, session_id: nil})
    assert :ok = RunHistory.finish(id, :completed)
    assert {:error, :run_unavailable} = RunHistory.record(id, %{event: :turn_completed})
    assert {:error, :run_unavailable} = RunHistory.record("unknown", %{event: :turn_completed})
    assert {:error, :invalid_checkpoint} = RunHistory.checkpoint("DEMO-178", String.duplicate("v", 101), "QA", "Check")
    send(history, {:DOWN, make_ref(), :process, self(), :normal})
    assert %{sessions: [%{status: "completed", event_count: 3, session_id: nil}]} = RunHistory.sessions("DEMO-178")
    assert RunHistory.safe_text(nil) == ""
  end

  test "the configured runtime history stores observations in its private default path", context do
    stop_supervised!(RunHistory)
    workspace = Path.join(context.root, "bound-workspace")
    write_workflow_file!(Workflow.workflow_file_path(), workspace_root: workspace, server_port: 0)
    start_supervised!({RunHistory, []})

    assert {:ok, id} = RunHistory.start_run(%{id: "attempt-issue", identifier: "ENG-42"})
    assert :ok = RunHistory.record_workflow(id, nil, {"Workflow reporting unavailable", "Optional capability missing"})
    assert [%{title: "Workflow reporting unavailable"}] = RunHistory.project_events(kind: "checkpoint").events
    assert [%{run_id: ^id} | _] = RunHistory.project_events().events
    assert File.regular?(Path.join([workspace, ".symphony", "history", id <> ".json"]))
  end

  test "raw project history and cursors preserve their original scope across reload and restart", context do
    workspace = Path.join(context.root, "workspace")
    File.mkdir_p!(workspace)
    workflow = Workflow.workflow_file_path()
    set_scope = fn slug -> write_workflow_file!(workflow, workspace_root: workspace, tracker_project_slug: slug) end

    set_scope.("project-a")
    issue_a = %{id: "issue-a", identifier: "ENG-42"}
    assert {:ok, a} = RunHistory.start_run(issue_a, scope_id: RunHistory.runtime_scope_id())
    assert :ok = RunHistory.finish(a, :completed)
    assert {:ok, unknown} = RunHistory.start_run(issue_a, scope_id: nil)
    assert :ok = RunHistory.finish(unknown, :completed)

    assert %{events: [%{run_id: ^a}], cursor: cursor_a, error: nil} = RunHistory.project_events(limit: 1)
    assert is_binary(cursor_a)
    assert [%{id: ^a}] = RunHistory.project_sessions("ENG-42").sessions
    assert Enum.map(RunHistory.sessions("ENG-42").sessions, & &1.id) |> Enum.sort() == Enum.sort([a, unknown])

    set_scope.("project-b")
    assert %{events: [], error: nil} = RunHistory.project_events()
    assert %{events: [], error: cursor_error} = RunHistory.project_events(limit: 1, cursor: cursor_a)
    assert cursor_error =~ "no longer available"
    assert RunHistory.project_events(issue: "ENG-42", issue_id: "issue-a", run_id: a).events == []
    assert RunHistory.project_sessions("ENG-42").sessions == []
    assert RunHistory.events(a).events != []

    issue_b = %{issue_a | id: "issue-b"}
    assert {:ok, b} = RunHistory.start_run(issue_b)
    assert :ok = RunHistory.finish(b, :completed)

    stop_supervised!(RunHistory)
    start_supervised!({RunHistory, path: Path.join(context.root, "history")})
    assert [%{id: ^b}] = RunHistory.project_sessions("ENG-42").sessions
    assert Enum.all?(RunHistory.project_events().events, &(&1.run_id == b))
    assert RunHistory.project_events(issue_id: "issue-a", run_id: a).events == []

    set_scope.("project-a")
    assert [%{id: ^a}] = RunHistory.project_sessions("ENG-42").sessions
    assert Enum.all?(RunHistory.project_events().events, &(&1.run_id == a))
    assert RunHistory.project_events(issue_id: "issue-b", run_id: b).events == []
    assert RunHistory.project_events(issue_id: "issue-a", run_id: unknown).events == []

    write_workflow_file!(workflow, tracker_kind: "memory", workspace_root: workspace)
    assert %{events: [], error: "Project history is unavailable for this runtime."} = RunHistory.project_events()
    assert %{sessions: [], error: "Project history is unavailable for this runtime."} = RunHistory.project_sessions("ENG-42")
  end

  test "verified profile storage preserves legacy saved sessions without exposing another store", context do
    stop_supervised!(RunHistory)
    path = Path.join([context.root, ".symphony", "history"])
    resolver = fn -> {:ok, %{id: "registered-profile", kind: :profile, root: context.root}} end
    start_supervised!({RunHistory, path: path, scope_resolver: resolver})
    assert {:ok, legacy} = RunHistory.start_run(%{id: "profile-issue", identifier: "ENG-42"}, scope_id: nil)
    assert :ok = RunHistory.finish(legacy, :completed)
    assert [%{id: ^legacy}] = RunHistory.project_sessions("ENG-42").sessions
    assert RunHistory.project_events(run_id: legacy, issue_id: "profile-issue").events != []
    assert %{sessions: [], error: "Session history is unavailable."} = RunHistory.project_sessions("ENG-42", AbsentHistory)
  end

  test "a transient dashboard broadcast outage does not lose the saved history", context do
    history = context.history
    {:ok, configured} = Registry.meta(SymphonyElixir.PubSub, :pubsub)
    # A missing adapter registration simulates a PubSub restart during persistence.
    Registry.put_meta(SymphonyElixir.PubSub, :pubsub, put_elem(configured, 1, :missing_history_adapter))

    try do
      assert {:ok, id} = RunHistory.start_run(%{id: "177", identifier: "DEMO-178"}, [], history)
      assert :ok = RunHistory.finish(id, :completed, history)
      assert File.regular?(Path.join([context.root, "history", id <> ".json"]))
      assert [%{status: "completed"}] = RunHistory.sessions("DEMO-178", history).sessions
    after
      Registry.put_meta(SymphonyElixir.PubSub, :pubsub, configured)
    end
  end

  test "AgentRunner persists real app-server messages and the final lifecycle", context do
    script = Path.join(context.root, "codex-fixture")

    File.write!(script, """
    #!/bin/sh
    count=0
    while IFS= read -r line; do
      count=$((count + 1))
      case "$count" in
        1) printf '%s\\n' '{"id":1,"result":{}}' ;;
        3) printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread-history"}}}' ;;
        4)
          printf '%s\\n' '{"id":3,"result":{"turn":{"id":"turn-history"}}}'
          printf '%s\\n' '{"method":"item/completed","params":{"item":{"id":"message-history","type":"agentMessage","phase":"final_answer","text":"Implementation is ready for review."}}}'
          printf '%s\\n' '{"method":"turn/completed"}'
          exit 0
          ;;
      esac
    done
    """)

    File.chmod!(script, 0o755)

    write_workflow_file!(Workflow.workflow_file_path(),
      workspace_root: Path.join(context.root, "workspaces"),
      tracker_kind: "memory",
      codex_command: script
    )

    issue = %Issue{id: "history-runner-id", identifier: "HISTORY-1", title: "Record a real run", state: "In Progress"}
    assert :ok = AgentRunner.run(issue, nil, history_server: context.history, issue_state_fetcher: fn _ -> {:ok, []} end)
    assert %{sessions: [%{id: run_id, status: "completed", session_id: "thread-history-turn-history"}]} = RunHistory.sessions("HISTORY-1", context.history)
    assert [%{title: "Agent result", text: "Implementation is ready for review."}] = RunHistory.events(run_id, [kind: "message"], context.history).events
  end

  test "a workspace hook failure still records a failed attempt", context do
    write_workflow_file!(Workflow.workflow_file_path(),
      workspace_root: Path.join(context.root, "workspaces"),
      tracker_kind: "memory",
      hook_after_create: "exit 17"
    )

    issue = %Issue{id: "history-failed-id", identifier: "HISTORY-2", title: "Failed workspace", state: "Todo"}

    capture_log(fn ->
      assert_raise RuntimeError, fn -> AgentRunner.run(issue, nil, history_server: context.history) end
    end)

    assert %{sessions: [%{id: run_id, status: "failed"}]} = RunHistory.sessions("HISTORY-2", context.history)
    assert hd(RunHistory.events(run_id, [], context.history).events).title == "Run failed"
  end
end
