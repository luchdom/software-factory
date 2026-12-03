defmodule SymphonyElixir.WorkflowReportingTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.{PromptBuilder, RunHistory, Workflow, WorkflowReporting}
  alias SymphonyElixir.Tracker.Issue

  @at "2026-11-18T23:59:55Z"
  @definition %{
    "version" => 1,
    "stages" => [
      %{"id" => "plan", "label" => "Planning", "team" => ["auditor"]},
      %{"id" => "audit", "label" => "Readiness audit", "team" => ["auditor"]},
      %{"id" => "implement", "label" => "Implementation", "team" => ["auditor"]}
    ],
    "roles" => [
      %{"id" => "auditor", "label" => "Auditor", "group" => "Assurance", "color" => "violet", "description" => "Check the plan", "output" => "Audit"}
    ]
  }

  test "freeze safe workflow definitions and reject ambiguous or unsupported data" do
    assert {:ok, view} = WorkflowReporting.definition(@definition)
    assert Enum.map(view.stages, & &1.id) == ~w(plan audit implement)
    assert :error = WorkflowReporting.definition(%{@definition | "version" => 2})
    assert :error = WorkflowReporting.definition(%{@definition | "stages" => []})
    assert :error = WorkflowReporting.definition(%{@definition | "roles" => @definition["roles"] ++ @definition["roles"]})
    assert :error = WorkflowReporting.definition(put_in(@definition["stages"], [%{"id" => "-unsafe", "label" => "Invalid", "team" => ["auditor"]}]))
    assert :error = WorkflowReporting.definition(put_in(@definition["stages"], [%{"id" => "safe", "label" => "label", "team" => ["other"]}]))
    assert :error = WorkflowReporting.definition(put_in(@definition["stages"], [%{"id" => "safe", "label" => "has\ncontrol", "team" => ["auditor"]}]))
    assert :error = WorkflowReporting.definition(Map.put(@definition, "tracker", %{"kind" => "unexpected"}))
    assert nil == WorkflowReporting.public(nil)
    assert %{coordinator_id: "root-thread", stages: [], agents: []} = WorkflowReporting.public(WorkflowReporting.new(nil, "root-thread"))
  end

  test "workflow config accepts only the supported reporting definition" do
    assert {:ok, %{workflow_reporting: @definition}} = Schema.parse(%{"workflow_reporting" => @definition})
    assert {:error, {:invalid_workflow_config, message}} = Schema.parse(%{"workflow_reporting" => %{@definition | "version" => 9}})
    assert message =~ "valid version 1"
    assert :error = WorkflowReporting.definition(put_in(@definition["stages"], [%{"id" => "safe", "label" => "Valid", "team" => nil}]))
  end

  test "reporting tool advertises bounded stage details and verification retry" do
    assert %{"inputSchema" => %{"additionalProperties" => false, "properties" => properties}} = DynamicTool.report_spec()
    assert "verification_retry" in properties["type"]["enum"]

    for field <- ~w(reason next_action) do
      assert %{"type" => "string", "maxLength" => 240, "description" => _} = properties[field]
    end
  end

  test "shipping prompt renders the frozen order and exposes a recovery handle only to its coordinator" do
    path = Path.expand("../../../workflows/WORKFLOW.md", __DIR__)
    workflow = Workflow.load(path)
    issue = %Issue{id: "issue", identifier: "ENG-42", title: "Example", description: "Confirm the inventory rule"}

    context = %{
      "project" => %{"name" => "Example", "linear_project" => "example", "guidance" => []},
      "delivery" => %{"workspace" => "/tmp/worktree", "branch" => "codex/example", "artifact_folder" => "/tmp/artifacts", "workflow_id" => "fixture"}
    }

    assert PromptBuilder.build_prompt(issue, workflow: workflow, project_context: context) =~ "Example"
    refute PromptBuilder.build_prompt(issue, workflow: workflow, project_context: context) =~ "symphony_report"

    reporting = %{
      "available" => true,
      "stages" => [%{"id" => "audit", "label" => "Readiness audit"}, %{"id" => "plan", "label" => "Planning"}],
      "first_stage" => "audit",
      "reply_handle" => "bound-recovery-handle"
    }

    opts = [workflow: workflow, project_context: context, workflow_reporting: reporting]
    prompt = PromptBuilder.build_prompt(issue, opts)
    assert prompt =~ ~s({"type":"stage_enter","stage":"audit"})
    assert prompt =~ ~s({"type":"stage_finish","occurrence_id":"COPY_ID_FROM_TOOL_RESULT","outcome":"completed"})
    assert length(:binary.matches(prompt, "bound-recovery-handle")) == 1
    assert String.starts_with?(prompt, "The host authorized this attempt to resume one request.")
    assert [{"audit", _}, {"plan", _}] = Regex.scan(~r/- `(audit|plan)` for ([^\n]+)/, prompt, capture: :all_but_first) |> Enum.map(&List.to_tuple/1)
  end

  test "keeps independent stage outcomes and restores the frozen order" do
    state = reporting()
    assert {:error, :unknown_stage_or_report_limit} = report(state, %{"type" => "stage_enter", "stage" => "other"})
    {state, plan} = enter(state, "plan")
    assert {:error, :stage_already_open} = report(state, %{"type" => "stage_enter", "stage" => "audit"})
    assert {:error, :stale_occurrence} = finish(state, "different", "completed")
    assert {:error, :invalid_report} = finish(state, plan, "inferred")
    assert {:ok, state, %{"outcome" => "completed"}, {"Stage completed", "Planning"}} = finish(state, plan, "completed")
    assert {:ok, ^state, %{"occurrence_id" => ^plan}, nil} = finish(state, plan, "completed")
    assert {:error, :stale_occurrence} = finish(state, plan, "skipped")

    {state, revision} = enter(state, "plan")
    assert revision != plan
    assert {:ok, state, %{"outcome" => "skipped"}, {"Stage skipped", "Planning"}} = finish(state, revision, "skipped")
    {state, unfinished} = enter(state, "implement")

    view = WorkflowReporting.public(state)
    assert view.coordinator_id == "root-thread"
    assert view.current_occurrence_id == unfinished
    assert [{^plan, "completed"}, {^revision, "skipped"}, {^unfinished, nil}] = Enum.map(view.occurrences, &{&1.id, &1.outcome})
    refute Enum.any?(view.occurrences, &(&1.stage_id == "audit"))
    assert {:ok, ^view} = WorkflowReporting.restore(view |> Jason.encode!() |> Jason.decode!())
    assert {:ok, nil} = WorkflowReporting.restore(nil)
    assert :error = WorkflowReporting.restore(%{"version" => 1})
    assert :error = WorkflowReporting.restore("invalid")
  end

  test "adds a public reason and next action and refuses to rewrite a finished result" do
    {state, occurrence} = enter(reporting(), "audit")
    reason = "The retry check still returns the wrong status."
    next_action = "Fix the status mapping and rerun the retry check."

    args = %{"type" => "stage_finish", "occurrence_id" => occurrence, "outcome" => "failed", "reason" => reason, "next_action" => next_action}
    result = %{"occurrence_id" => occurrence, "outcome" => "failed"}
    text = "Readiness audit · " <> reason
    assert {:ok, state, ^result, {"Stage failed", ^text}} = report(state, args)
    assert [%{id: ^occurrence, outcome: "failed", reason: ^reason, next_action: ^next_action}] = WorkflowReporting.public(state).occurrences
    assert {:ok, ^state, ^result, nil} = WorkflowReporting.report(state, args, "2026-11-19T00:00:01Z")

    for conflicting <- [
          %{args | "reason" => "The retry check timed out."},
          %{args | "next_action" => "Wait for a reply."},
          %{args | "outcome" => "interrupted"},
          Map.drop(args, ~w(reason next_action))
        ] do
      assert {:error, :stale_occurrence} = report(state, conflicting)
    end

    {state, newer} = enter(state, "audit")
    assert {:ok, ^state, ^result, nil} = report(state, args)
    assert WorkflowReporting.public(state).current_occurrence_id == newer
  end

  test "allows detail only for the supported outcomes and requires a blocked reason" do
    {state, occurrence} = enter(reporting(), "audit")
    args = %{"type" => "stage_finish", "occurrence_id" => occurrence, "outcome" => "blocked"}
    reason = "The signed test build is missing."

    for invalid <- [
          args,
          Map.put(args, "next_action", "Provide the signed test build."),
          Map.put(args, "reason", "   "),
          Map.put(args, "reason", nil),
          Map.put(args, "reason", [reason]),
          Map.put(args, "reason", "Output\nThe raw failure text"),
          Map.put(args, "reason", "Output\u2028The raw failure text"),
          Map.put(args, "reason", "See https://fixture.invalid/build."),
          Map.put(args, "reason", "See //fixture.invalid/build."),
          Map.put(args, "reason", String.duplicate("é", 121)),
          Map.merge(args, %{"reason" => reason, "output" => "The raw failure output"}),
          Map.merge(args, %{"reason" => reason, "next_action" => "Open file:///private/build/receipt."}),
          Map.merge(args, %{"reason" => reason, "outcome" => "completed"}),
          Map.merge(args, %{"reason" => reason, "outcome" => "skipped"})
        ] do
      assert {:error, :invalid_report} = report(state, invalid)
    end

    assert {:error, :invalid_report} = report(reporting(), %{"type" => "stage_enter", "stage" => "plan", "reason" => reason})
    assert {:ok, _, _, {"Stage blocked", "Readiness audit · The signed test build is missing."}} = report(state, Map.put(args, "reason", reason))
    assert {:error, :invalid_report} = finish(state, occurrence, "failed")
    {:ok, failed, _, _} = report(state, Map.merge(args, %{"outcome" => "failed", "reason" => reason}))
    legacy = failed |> WorkflowReporting.public() |> Jason.encode!() |> Jason.decode!()
    [old] = legacy["occurrences"]
    assert {:ok, %{occurrences: [restored]}} = WorkflowReporting.restore(%{legacy | "occurrences" => [Map.delete(old, "reason")]})
    refute Map.has_key?(restored, :reason)

    interrupted = Map.merge(args, %{"outcome" => "interrupted", "next_action" => String.duplicate("é", 120)})
    assert {:ok, _, _, {"Stage interrupted", "Readiness audit"}} = report(state, interrupted)
  end

  @tag :tmp_dir
  test "restores a blocked stage and its redacted checkpoint from private history", %{tmp_dir: root} do
    path = Path.join(root, "history")
    history = start_supervised!({RunHistory, [path: path, name: nil]})
    issue = %Issue{id: "issue", identifier: "ENG-42", title: "Verify the release"}
    assert {:ok, run} = RunHistory.start_run(issue, [scope_id: nil], history)
    {state, occurrence} = enter(reporting(), "audit")
    credential = "sk-ABCDEFGHIJKLMNOPQRST"
    next_action = "Configure the test signer and rerun checks."

    details = %{"reason" => "The signing service rejected #{credential}.", "next_action" => next_action}
    args = Map.merge(details, %{"type" => "stage_finish", "occurrence_id" => occurrence, "outcome" => "blocked"})
    assert {:ok, state, _, observation} = report(state, args)

    view = WorkflowReporting.public(state)
    reason = "The signing service rejected [credential omitted]."
    assert [%{id: ^occurrence, outcome: "blocked", reason: ^reason, next_action: ^next_action}] = view.occurrences
    assert :ok = RunHistory.record_workflow(run, view, observation, history)
    assert :ok = RunHistory.finish(run, :failed, history)
    refute File.read!(Path.join(path, run <> ".json")) =~ credential

    stop_supervised!(RunHistory)
    history = start_supervised!({RunHistory, [path: path, name: nil]})
    assert [%{id: ^run, workflow: ^view}] = RunHistory.sessions(issue.identifier, history).sessions
    assert [%{title: "Stage blocked", text: "Readiness audit · " <> ^reason}] = RunHistory.events(run, [kind: "checkpoint"], history).events

    saved = view |> Jason.encode!() |> Jason.decode!()
    [entry] = saved["occurrences"]

    for invalid <- [
          "not an occurrence",
          Map.drop(entry, ["reason"]),
          Map.drop(entry, ["finished_at"]),
          Map.put(entry, "reason", credential),
          Map.put(entry, "reason", %{"raw_log" => "The log"}),
          Map.put(entry, "other", "Extra field"),
          Map.put(entry, "outcome", "completed"),
          Map.put(entry, "next_action", "See https://fixture.invalid/.")
        ] do
      assert :error = WorkflowReporting.restore(%{saved | "occurrences" => [invalid]})
    end

    assert :error = WorkflowReporting.restore(Map.put(saved, "other", "Extra field"))
  end

  test "binds same-role specialists to their parent and only closes the addressed wait" do
    {state, occurrence} = enter(reporting(), "audit")
    {state, []} = started(state, "stranger", "outside-run", "auditor")
    refute WorkflowReporting.known_thread?(state, "stranger")
    {state, []} = started(state, "audit-a", "root-thread", "auditor")
    {state, []} = started(state, "audit-b", "root-thread", "auditor")

    open = %{
      "type" => "wait_open",
      "occurrence_id" => occurrence,
      "requester_id" => "audit-b",
      "responder_id" => "root",
      "question" => "Which requirements are binding?"
    }

    assert {:error, :invalid_wait} = report(state, %{open | "responder_id" => "stranger"})
    assert {:ok, state, %{"request_id" => id, "revision" => rev}, {"Agent wait opened", ""}} = report(state, open)
    {state, []} = item(state, "root-thread", "retired", activity("audit-a-result", "audit-a", "completed"))
    assert state.agents["audit-a"].status == "working"
    {state, []} = item(state, "root-thread", "turn", activity("audit-a-result", "audit-a", "completed"))
    {state, []} = notify(state, "thread/status/changed", %{"threadId" => "audit-b", "status" => %{"type" => "active", "activeFlags" => ["waitingOnUserInput"]}})
    {state, []} = notify(state, "thread/status/changed", %{"threadId" => "audit-a", "status" => %{"type" => "active", "activeFlags" => []}})
    assert [%{id: "audit-a", role: "auditor", status: "completed"}, %{id: "audit-b", role: "auditor", status: "waiting"}] = WorkflowReporting.public(state).agents
    assert [%{requester_id: "audit-b", responder_id: "root-thread", status: "open"}] = WorkflowReporting.public(state).waits

    close = %{"type" => "wait_close", "occurrence_id" => occurrence, "request_id" => id, "revision" => rev, "outcome" => "resolved"}
    assert {:error, :stale_wait} = report(state, %{close | "revision" => "old"})
    assert {:ok, state, %{"request_id" => ^id}, {"Agent wait resolved", ""}} = report(state, close)
    assert {:ok, ^state, %{"outcome" => "resolved"}, nil} = report(state, close)
    assert {:error, :stale_wait} = report(state, %{close | "outcome" => "canceled"})
    assert [%{status: "resolved", question: "Which requirements are binding?"}] = WorkflowReporting.public(state).waits
    assert {:ok, state, %{"request_id" => second_id, "revision" => second_rev}, _} = report(state, open)
    second_close = %{close | "request_id" => second_id, "revision" => second_rev, "outcome" => "canceled"}
    assert {:ok, state, _, {"Agent wait canceled", ""}} = report(state, second_close)
    assert [%{id: ^id, status: "resolved"}, %{id: ^second_id, status: "canceled"}] = WorkflowReporting.public(state).waits

    snapshot = WorkflowReporting.public(state)
    assert {:ok, ^snapshot} = WorkflowReporting.restore(snapshot |> Jason.encode!() |> Jason.decode!())
  end

  test "only requests metadata for reported child candidates on the bound tree" do
    state = reporting()

    spawn = %{
      "type" => "collabAgentToolCall",
      "senderThreadId" => "root-thread",
      "tool" => "spawnAgent",
      "status" => "completed",
      "receiverThreadIds" => ["child-one", "child-two", "child-one", "bad id"],
      "agentsStates" => %{"child-one" => %{"status" => "running", "message" => "private deliberation"}}
    }

    assert {^state, []} = item(state, "unrelated", "turn", spawn)
    assert {^state, []} = item(state, "root-thread", "turn", %{spawn | "senderThreadId" => "unrelated"})
    assert {state, ["child-one", "child-two"]} = item(state, "root-thread", "turn", spawn)
    assert {^state, []} = item(state, "root-thread", "turn", spawn)
    assert ^state = WorkflowReporting.lookup_result(state, "unknown-read", %{"id" => "unrelated"})
    state = WorkflowReporting.lookup_result(state, "child-two", %{"id" => "child-two", "parentThreadId" => "outside-run", "agentRole" => "auditor"})

    state =
      WorkflowReporting.lookup_result(state, "child-one", %{
        "id" => "child-one",
        "agentRole" => "auditor"
      })

    assert [%{id: "child-one", parent_id: "root-thread", role: "auditor", status: "working"}] = WorkflowReporting.public(state).agents
    assert {state, []} = item(state, "root-thread", "turn", %{spawn | "tool" => "wait", "agentsStates" => %{"child-one" => %{"status" => "errored"}}})
    assert [%{status: "failed"}] = WorkflowReporting.public(state).agents
    refute inspect(WorkflowReporting.public(state)) =~ "private deliberation"
  end

  test "native activities verify the child and direct parent on the bound turn" do
    state = reporting()
    start = activity("call_a", "child", "started")
    metadata = %{"id" => "child", "parentThreadId" => "root-thread", "agentRole" => "auditor", "preview" => "Private prompt"}

    assert {^state, []} = notify(state, "item/started", %{"threadId" => "root-thread", "turnId" => "turn", "item" => start, "startedAtMs" => 100})
    assert {^state, []} = item(state, "outside-run", "turn", start)
    assert {^state, []} = item(state, "root-thread", "retired", start)
    assert {^state, []} = item(state, "root-thread", "turn", %{start | "agentThreadId" => "root-thread"})
    assert {^state, []} = item(state, "root-thread", "turn", %{start | "agentThreadId" => "bad id"})
    assert {pending, ["child"]} = item(state, "root-thread", "turn", start)
    assert {^pending, []} = item(pending, "root-thread", "turn", start)
    refute WorkflowReporting.known_thread?(pending, "child")
    assert WorkflowReporting.public(pending).agents == []

    disagreeing_source = %{"subAgent" => %{"thread_spawn" => %{"parent_thread_id" => "outside-run"}}}

    for invalid <- [
          %{metadata | "id" => "different"},
          %{metadata | "parentThreadId" => "outside-run"},
          Map.delete(metadata, "parentThreadId"),
          Map.put(metadata, "source", disagreeing_source)
        ] do
      rejected = WorkflowReporting.lookup_result(pending, "child", invalid)
      assert WorkflowReporting.public(rejected).agents == []
      assert {^rejected, []} = item(rejected, "root-thread", "turn", start)
    end

    {pending, []} = notify(pending, "thread/status/changed", %{"threadId" => "child", "status" => %{"type" => "active", "activeFlags" => ["waitingOnApproval"]}})
    assert {^pending, []} = item(pending, "root-thread", "turn", start)
    matching_source = %{"subAgent" => %{"thread_spawn" => %{"parent_thread_id" => "root-thread"}}}
    metadata = Map.merge(metadata, %{"status" => %{"type" => "idle"}, "source" => matching_source})
    state = WorkflowReporting.lookup_result(pending, "child", metadata)
    assert WorkflowReporting.public(state).agents == [%{id: "child", parent_id: "root-thread", role: "auditor", status: "waiting"}]
    assert {^state, []} = item(state, "root-thread", "turn", start)
    refute inspect(state) =~ "Private prompt"
  end

  test "preserves terminal native activity received during a lookup for a nested child" do
    state = reporting()
    {state, []} = started(state, "parent", "root-thread", "auditor")
    started = activity("call_nested", "nested-child", "started")
    completed = activity("subagent-completed-child-turn", "nested-child", "completed")

    assert {pending, ["nested-child"]} = item(state, "parent", "child-turn", started)
    assert {^pending, []} = item(pending, "root-thread", "turn", completed)

    other_parent_status = %{
      "type" => "collabAgentToolCall",
      "senderThreadId" => "root-thread",
      "tool" => "wait",
      "agentsStates" => %{"nested-child" => %{"status" => "errored"}}
    }

    assert {^pending, []} = item(pending, "root-thread", "turn", other_parent_status)
    assert {pending, []} = item(pending, "parent", "child-turn", completed)
    assert {pending, []} = item(pending, "parent", "child-turn", activity("call_later", "nested-child", "interacted"))

    metadata = %{
      "id" => "nested-child",
      "source" => %{"subAgent" => %{"thread_spawn" => %{"parent_thread_id" => "parent", "agent_role" => "undisclosed-role"}}},
      "status" => %{"type" => "active", "activeFlags" => []}
    }

    state = WorkflowReporting.lookup_result(pending, "nested-child", metadata)
    assert [%{id: "nested-child", parent_id: "parent", role: nil, status: "completed"}, %{id: "parent", status: "working"}] = WorkflowReporting.public(state).agents
    assert {^state, []} = notify(state, "thread/status/changed", %{"threadId" => "nested-child", "status" => %{"type" => "idle"}})
    assert {^state, []} = item(state, "parent", "child-turn", started)
  end

  test "allows a fresh event to retry a lookup that ended with the previous turn" do
    state = reporting()
    assert {state, ["child"]} = item(state, "root-thread", "turn", activity("call_a", "child", "started"))
    state = WorkflowReporting.begin_turn(state)

    metadata = %{"id" => "child", "parentThreadId" => "root-thread", "agentRole" => "auditor"}
    assert ^state = WorkflowReporting.lookup_result(state, "child", metadata)

    params = %{"threadId" => "root-thread", "turnId" => "next-turn", "item" => activity("call_b", "child", "interrupted")}
    assert {state, ["child"]} = WorkflowReporting.notification(state, %{"method" => "item/completed", "params" => params}, "next-turn")
    state = WorkflowReporting.lookup_result(state, "child", metadata)
    assert [%{status: "interrupted"}] = WorkflowReporting.public(state).agents
  end

  test "bounds pending native lookups and recent replay IDs" do
    {state, count} =
      Enum.reduce(1..70, {reporting(), 0}, fn number, {state, count} ->
        event = activity("call_#{number}", "child-#{number}", "started")
        {state, ids} = item(state, "root-thread", "turn", event)
        {state, count + length(ids)}
      end)

    assert count == 64

    state =
      Enum.reduce(1..150, state, fn number, state ->
        assert {state, []} = item(state, "root-thread", "turn", activity("followup_#{number}", "child-1", "interacted"))
        state
      end)

    assert length(state.recent_activity) == 128
  end

  test "reopens a verified specialist on a new child turn and accepts only that turn's terminal state" do
    state = reporting()
    {state, []} = started(state, "child", "root-thread", "auditor")
    {state, []} = child_turn(state, "turn/started", "child", "first-child-turn", "inProgress")
    {state, []} = child_turn(state, "turn/completed", "child", "first-child-turn", "completed")
    assert [%{status: "completed"}] = WorkflowReporting.public(state).agents

    {state, []} = item(state, "root-thread", "turn", activity("call_queue", "child", "interacted"))
    assert [%{status: "completed"}] = WorkflowReporting.public(state).agents

    waiting = %{"threadId" => "child", "status" => %{"type" => "active", "activeFlags" => ["waitingOnUserInput"]}}
    assert {^state, []} = notify(state, "thread/status/changed", waiting)
    assert {^state, []} = child_turn(state, "turn/started", "child", "first-child-turn", "inProgress")
    assert {^state, []} = child_turn(state, "turn/started", "child", "bad turn id", "inProgress")
    assert {^state, []} = child_turn(state, "turn/started", "foreign", "foreign-turn", "inProgress")
    assert {^state, []} = child_turn(state, "turn/started", "root-thread", "retired-root-turn", "inProgress")

    stale_read = %{"id" => "child", "parentThreadId" => "root-thread", "status" => waiting["status"]}
    assert ^state = WorkflowReporting.lookup_result(state, "child", stale_read)

    {state, []} = child_turn(state, "turn/started", "child", "next-child-turn", "inProgress")
    assert [%{status: "working"}] = WorkflowReporting.public(state).agents
    {state, []} = notify(state, "thread/status/changed", waiting)
    assert [%{status: "waiting"}] = WorkflowReporting.public(state).agents

    assert {^state, []} = child_turn(state, "turn/completed", "child", "first-child-turn", "failed")
    assert {^state, []} = child_turn(state, "turn/completed", "foreign", "next-child-turn", "interrupted")
    assert {^state, []} = child_turn(state, "turn/started", "child", "next-child-turn", "inProgress")
    assert {^state, []} = child_turn(state, "turn/started", "child", "conflicting-child-turn", "inProgress")
    {state, []} = child_turn(state, "turn/completed", "child", "conflicting-child-turn", "failed")
    assert [%{status: "waiting"}] = WorkflowReporting.public(state).agents
    assert {^state, []} = notify(state, "thread/status/changed", %{"threadId" => "child", "status" => %{"type" => "idle"}})

    {state, []} = item(state, "root-thread", "turn", activity("subagent-completed-first-child-turn", "child", "completed"))
    {state, []} = item(state, "root-thread", "turn", activity("call_queue_during_wait", "child", "interacted"))
    assert [%{status: "waiting"}] = WorkflowReporting.public(state).agents

    {state, []} = child_turn(state, "turn/completed", "child", "next-child-turn", "completed")
    assert [%{status: "completed"}] = WorkflowReporting.public(state).agents
    assert {^state, []} = child_turn(state, "turn/started", "child", "conflicting-child-turn", "inProgress")
    {state, []} = started(state, "other-child", "root-thread", "auditor")

    state =
      Enum.reduce(1..130, state, fn index, state ->
        {state, []} = item(state, "root-thread", "turn", activity("call_message_#{index}", "other-child", "interacted"))
        state
      end)

    assert {^state, []} = child_turn(state, "turn/started", "child", "first-child-turn", "inProgress")
  end

  test "remembers a terminal-first turn for a verified child before permitting a fresh start" do
    {state, []} = started(reporting(), "child", "root-thread", "auditor")
    {state, []} = item(state, "root-thread", "turn", activity("previous-completion", "child", "completed"))
    {state, []} = child_turn(state, "turn/completed", "child", "terminal-first", "failed")
    assert [%{status: "completed"}] = WorkflowReporting.public(state).agents
    assert {^state, []} = child_turn(state, "turn/started", "child", "terminal-first", "inProgress")

    {state, []} = child_turn(state, "turn/started", "child", "fresh", "inProgress")
    assert [%{status: "working"}] = WorkflowReporting.public(state).agents
    {state, []} = child_turn(state, "turn/completed", "child", "fresh", "completed")
    assert [%{status: "completed"}] = WorkflowReporting.public(state).agents
  end

  test "bounds turn IDs per specialist and closes a matching active turn at capacity" do
    {state, []} = started(reporting(), "child", "root-thread", "auditor")
    {state, []} = started(state, "other-child", "root-thread", "auditor")

    state =
      Enum.reduce(1..126, state, fn number, state ->
        turn = "child-turn-#{number}"
        {state, []} = child_turn(state, "turn/started", "child", turn, "inProgress")
        assert %{status: "working"} = state.agents["child"]
        {state, []} = child_turn(state, "turn/completed", "child", turn, "completed")
        state
      end)

    {state, []} = child_turn(state, "turn/started", "child", "active-at-capacity", "inProgress")
    {state, []} = child_turn(state, "turn/completed", "child", "terminal-at-capacity", "failed")
    assert %{status: "working"} = state.agents["child"]
    assert {^state, []} = child_turn(state, "turn/completed", "child", "overflow", "failed")
    {state, []} = child_turn(state, "turn/completed", "child", "active-at-capacity", "failed")
    assert %{status: "failed"} = state.agents["child"]
    assert {^state, []} = child_turn(state, "turn/started", "child", "child-turn-1", "inProgress")
    assert {^state, []} = child_turn(state, "turn/started", "child", "child-turn-129", "inProgress")

    {state, []} = child_turn(state, "turn/started", "other-child", "other-turn", "inProgress")
    {state, []} = child_turn(state, "turn/completed", "other-child", "other-turn", "interrupted")
    assert %{status: "interrupted"} = state.agents["other-child"]
  end

  test "native specialists remain visible for a plain workflow without stage reporting" do
    state = WorkflowReporting.new(nil, "root-thread")
    assert %{coordinator_id: "root-thread", version: nil, stages: [], agents: []} = plain = WorkflowReporting.public(state)
    assert {:ok, ^plain} = plain |> Jason.encode!() |> Jason.decode!() |> WorkflowReporting.restore()
    {state, []} = started(state, "observed-child", "root-thread", "undisclosed-role")

    assert %{version: nil, stages: [], roles: [], agents: [%{id: "observed-child", parent_id: "root-thread", role: nil, status: "working"}]} =
             view = WorkflowReporting.public(state)

    saved = view |> Jason.encode!() |> Jason.decode!()
    assert {:ok, ^view} = WorkflowReporting.restore(saved)
    assert :error = WorkflowReporting.restore(%{saved | "coordinator_id" => nil})
  end

  test "ignores incomplete metadata and preserves meaningful thread statuses" do
    state = reporting()
    refute WorkflowReporting.known_thread?(nil, "root-thread")
    assert {^state, []} = notify(state, "unknown", %{})
    assert {^state, []} = notify(state, "thread/started", %{"thread" => nil})

    {state, []} = started(state, "unlabeled", "root-thread", nil)
    assert %{role: nil} = state.agents["unlabeled"]
    {state, []} = notify(state, "thread/status/changed", %{"threadId" => "unlabeled", "status" => %{"type" => "idle"}})
    assert %{status: "idle"} = state.agents["unlabeled"]
    assert {^state, []} = notify(state, "thread/status/changed", %{"threadId" => "unlabeled", "status" => %{"type" => "notLoaded"}})
    {state, []} = notify(state, "thread/status/changed", %{"threadId" => "unlabeled", "status" => %{"type" => "systemError"}})
    assert %{status: "failed"} = state.agents["unlabeled"]

    spawn = %{
      "type" => "collabAgentToolCall",
      "senderThreadId" => "root-thread",
      "tool" => "spawnAgent",
      "status" => "completed",
      "receiverThreadIds" => ["missing"],
      "agentsStates" => %{}
    }

    {candidate, ["missing"]} = item(state, "root-thread", "turn", spawn)
    assert WorkflowReporting.lookup_result(candidate, "missing", nil) == state

    saved = state |> WorkflowReporting.public() |> Jason.encode!() |> Jason.decode!()
    assert :error = WorkflowReporting.restore(%{saved | "occurrences" => nil})
    assert :error = WorkflowReporting.restore(%{saved | "occurrences" => [%{"unknown" => true}]})
  end

  defp reporting do
    {:ok, definition} = WorkflowReporting.definition(@definition)
    WorkflowReporting.new(definition, "root-thread")
  end

  defp report(state, args), do: WorkflowReporting.report(state, args, @at)

  defp enter(state, stage) do
    assert {:ok, state, %{"occurrence_id" => occurrence}, {"Stage entered", _label}} = report(state, %{"type" => "stage_enter", "stage" => stage})
    {state, occurrence}
  end

  defp finish(state, id, outcome), do: report(state, %{"type" => "stage_finish", "occurrence_id" => id, "outcome" => outcome})

  defp started(state, id, parent, role),
    do: notify(state, "thread/started", %{"thread" => %{"id" => id, "parentThreadId" => parent, "agentRole" => role, "status" => %{"type" => "active", "activeFlags" => []}}})

  defp item(state, thread, turn, item), do: notify(state, "item/completed", %{"threadId" => thread, "turnId" => turn, "item" => item, "completedAtMs" => 101})

  defp child_turn(state, method, child, turn, status), do: notify(state, method, %{"threadId" => child, "turn" => %{"id" => turn, "status" => status}})

  defp activity(id, child, kind) do
    %{"type" => "subAgentActivity", "kind" => kind, "id" => id, "agentThreadId" => child, "agentPath" => "/root/auditor", "model" => nil, "reasoningEffort" => nil}
  end

  defp notify(state, method, params), do: WorkflowReporting.notification(state, %{"method" => method, "params" => params}, "turn")
end
