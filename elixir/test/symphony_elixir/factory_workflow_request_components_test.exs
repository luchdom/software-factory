defmodule SymphonyElixirWeb.FactoryWorkflowRequestComponentsTest do
  use ExUnit.Case

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias SymphonyElixir.{OperatorDecision, PathSafety, TestSupport, Workflow, WorkflowReporting, WorkflowStore}
  alias SymphonyElixirWeb.{FactoryRequests, FactoryWorkflow}

  @at "2026-11-18T18:50:00Z"
  @finished "2026-11-18T19:00:00Z"
  @revisited "2026-11-18T19:03:00Z"
  @issue "FACTORY-12"
  @options [
    %{id: "1", label: "Use the current approval", description: "Continue with the verified profile and existing Workpad."},
    %{id: "2", label: "Wait for another review", description: "Keep the issue held while the next review checks the revised requirements."}
  ]

  test "a new occurrence stays current while the inspector keeps prior explicit results and skipped-over stages" do
    {:ok, definition} = WorkflowReporting.definition(definition())
    state = WorkflowReporting.new(definition, "coordinator")

    results = [
      {"plan", "completed", "Completed"},
      {"verify", "skipped", "Skipped"},
      {"audit", "failed", "Failed"},
      {"deliver", "interrupted", "Interrupted"}
    ]

    {recorded, state} = Enum.map_reduce(results, state, &report_result/2)
    assert %{stage: %{result: "Failed"}} = FactoryWorkflow.present(WorkflowReporting.public(state), true, "audit", nil)
    {:ok, revisited, %{"occurrence_id" => current}, _activity} = enter(state, "audit", @revisited)
    {_id, old_audit, _label} = Enum.find(recorded, &(elem(&1, 0) == "audit"))

    assert {:error, :stale_occurrence} = finish(revisited, old_audit, "completed")
    assert {:ok, ^revisited, _, nil} = finish(revisited, old_audit, "failed")
    assert {:error, :stage_already_open} = enter(revisited, "untouched")

    report = WorkflowReporting.public(revisited)
    model = FactoryWorkflow.present(report, true, nil, nil)
    assert %{result: "Current", occurrence: %{id: ^current, outcome: nil}, history: [%{id: ^current}, %{id: ^old_audit, outcome: "failed"}]} = model.stage
    assert model.current_stage == model.stage

    for {id, _occurrence, label} <- Enum.reject(recorded, &(elem(&1, 0) == "audit")) do
      assert %{result: ^label} = Enum.find(model.stages, &(&1.id == id))
    end

    assert %{result: "Unreported", occurrence: nil} = Enum.find(model.stages, &(&1.id == "untouched"))
    assert %{text: "Deliver · Interrupted"} = model.result
    assert %{stage: %{result: "Skipped"}, current_stage: %{result: "Current"}} = FactoryWorkflow.present(report, true, "verify", nil)

    rendered = render_workflow(model, %{run: run(true, "running"), inspection: true})
    assert text(rendered, "#stage-history-audit") =~ "Failed"
    assert text(rendered, "#stage-history-audit") =~ old_audit
    assert text(rendered, "#factory-inspector") =~ "Follow session"
    assert Floki.attribute(rendered, "#factory-stage-result", "data-observation") == [model.result.id]

    {:ok, saved} = report |> Jason.encode!() |> Jason.decode!() |> WorkflowReporting.restore()
    historical = FactoryWorkflow.present(saved, false, nil, nil)
    assert %{result: "Outcome unreported", occurrence: %{id: ^current}, history: [_, %{id: ^old_audit}]} = historical.stage
    assert text(render_workflow(historical, %{run: run(false, "interrupted"), run_key: "saved-attempt"}), ".issue-line") =~ "Saved session · Interrupted"
  end

  test "failure explanations stay with their occurrence and render as plain text" do
    previous = %{
      id: "earlier",
      stage_id: "acceptance",
      entered_at: @at,
      finished_at: @finished,
      outcome: "interrupted",
      reason: "The browser disconnected.",
      next_action: "Reconnect the browser."
    }

    current = %{previous | id: "latest", outcome: "blocked", reason: "Missing <test> harness.", next_action: "Install the harness."}
    report = %{stages: [%{id: "acceptance", label: "Acceptance"}], occurrences: [previous, current]}
    model = FactoryWorkflow.present(report, false, "acceptance", nil)
    rendered = render_workflow(model, %{run: run(false, "failed")})

    assert text(rendered, "#factory-stage-problem[data-state=waiting]") =~ "Acceptance · Blocked"
    assert text(rendered, "#factory-inspector [data-occurrence=latest]") =~ "Missing <test> harness."
    assert text(rendered, "#factory-inspector [data-occurrence=latest]") =~ "Install the harness."
    assert text(rendered, "#stage-history-acceptance [data-occurrence=earlier]") =~ "The browser disconnected."
    assert text(rendered, "#stage-history-acceptance [data-occurrence=earlier]") =~ "Reconnect the browser."
    assert Floki.find(rendered, ".factory-stage-explanation test") == []
    assert Floki.find(rendered, ".factory-stage-explanation a") == []
  end

  test "automatic verification reports only its bound active occurrence without changing stage outcome" do
    stages = [%{id: "acceptance", label: "Acceptance"}, %{id: "review", label: "Review"}]
    occurrence = %{id: "active-check", stage_id: "acceptance", entered_at: @at, finished_at: nil, outcome: nil}
    report = %{stages: stages, occurrences: [occurrence], current_occurrence_id: occurrence.id}
    verification = %{occurrence_id: occurrence.id, status: "running", step: "Browser checks"}
    running = Map.put(report, :verification, verification)
    model = FactoryWorkflow.present(running, true, nil, nil)
    rendered = render_workflow(model, %{run: run(true, "running")})

    assert text(rendered, "#stage-acceptance") =~ "Current"
    assert text(rendered, ".session-work .factory-verification-progress h3") == "Automatic verification · Running"
    assert Floki.attribute(rendered, ".session-work .factory-verification-progress h3", "role") == ["status"]
    assert text(rendered, "#factory-inspector .factory-verification-progress") =~ "Browser checks"

    blocked = Map.merge(verification, %{status: "blocked", reason: "Browser tooling unavailable.", next_action: "Set up Chromium."})
    model = FactoryWorkflow.present(%{running | verification: blocked}, true, "acceptance", nil)
    rendered = render_workflow(model, %{run: run(true, "running")})
    assert text(rendered, "#stage-acceptance") =~ "Current"
    assert text(rendered, "#factory-inspector .factory-verification-progress") =~ "Set up Chromium."
    refute text(rendered, "#factory-stage-problem") =~ "Blocked"

    foreign_stage = FactoryWorkflow.present(running, true, "review", nil)
    assert Floki.find(render_workflow(foreign_stage, %{}), "#factory-inspector .factory-verification-progress") == []
    assert %{verification: nil} = FactoryWorkflow.present(running, false, nil, nil)
    assert %{verification: nil} = FactoryWorkflow.present(%{running | current_occurrence_id: "another"}, true, nil, nil)
    unknown = %{running | verification: %{verification | status: "unknown"}}
    assert %{verification: nil} = FactoryWorkflow.present(unknown, true, nil, nil)
  end

  test "same-role specialists keep independent lifetimes and only the active wait exposes its intended responder" do
    model = FactoryWorkflow.present(specialist_report(), true, "audit", "auditor-aaaa1111")
    assert [%{requester: "Auditor", responder: "Product manager", label: "Auditor is waiting for Product manager", action: "View request"} = wait] = model.waits
    assert %{status_label: "Waiting for Product manager", instance: "aaaa1111"} = model.agent

    expected = %{
      "coordinator" => "Session active",
      "auditor-aaaa1111" => "Waiting for Product manager",
      "auditor-bbbb2222" => "Complete",
      "product-manager" => "Working",
      "tool-starting" => "Starting",
      "tool-idle" => "Idle",
      "tool-feedback" => "Waiting for feedback",
      "tool-failed" => "Failed",
      "tool-interrupted" => "Interrupted",
      "tool-unreported" => "Unreported"
    }

    assert Map.new(model.agents, &{&1.id, &1.status_label}) == expected
    assert %{instance: "bbbb2222"} = Enum.find(model.agents, &(&1.id == "auditor-bbbb2222"))
    assert %{label: "Verified specialist", instance: "reported"} = Enum.find(model.agents, &(&1.id == "tool-unreported"))

    rendered = render_workflow(model, %{run: run(true, "running"), request: FactoryRequests.present(request())})
    assert text(rendered, "[data-kind=owner]") =~ "Waiting for owner"
    assert text(rendered, "[data-kind=agent]") =~ "Auditor is waiting for Product manager"
    assert text(rendered, ".roster-agent[phx-value-id=auditor-bbbb2222]") =~ "Complete"
    assert text(rendered, "#factory-inspector") =~ "Review the delivery evidence"

    inspection = render_request(Map.put(wait, :identifier, @issue), %{writable: false})
    assert text(inspection, "dialog") =~ "Agent request"
    assert text(inspection, "dialog") =~ "Auditor → Product manager"
    assert Floki.find(inspection, "form") == []

    saved = FactoryWorkflow.present(specialist_report(), false, nil, nil)
    assert saved.waits == []
    assert %{status_label: "Unreported"} = Enum.find(saved.agents, &(&1.id == "auditor-aaaa1111"))
  end

  test "directory search, retained activity and frozen definition use the selected run's evidence" do
    model = FactoryWorkflow.present(specialist_report(), true, "audit", "auditor-bbbb2222")

    recent = [
      %{kind: "checkpoint", title: "Stage entered", text: "Audit", at: @at},
      %{kind: "message", title: "Public agent update", text: "Ready", at: "Saved time unavailable"},
      %{kind: "lifecycle", title: "Historical run", text: "Last observation unknown", at: nil}
    ]

    directory = fn search, trace, events ->
      assigns = %{model: model, search: search, recent: events, trace: trace, inspection: true}
      render_component(&FactoryWorkflow.directory/1, assigns) |> Floki.parse_fragment!()
    end

    filtered = directory.("  BBBB2222 ", "activity", recent)
    assert Floki.attribute(filtered, ".agent-card", "phx-value-id") == ["auditor-bbbb2222"]
    assert Floki.attribute(filtered, ".agent-card", "aria-pressed") == ["true"]
    assert text(filtered, ".trace-log") =~ "Public agent update"
    assert text(directory.("Missing agent", "activity", []), ".panel-empty") =~ "No matching agents"
    assert text(directory.("Auditor", "activity", []), ".trace-body") =~ "No retained activity."
    assert text(directory.("Auditor", "plan", recent), ".trace-body ol") =~ "Stage entered"
    refute text(directory.("Auditor", "plan", recent), ".trace-body ol") =~ "Public agent update"
    assert text(directory.("Auditor", "plan", []), ".trace-body") =~ "No saved checkpoint or decision events."

    definition = render_component(&FactoryWorkflow.definition/1, model: model) |> Floki.parse_fragment!()
    assert text(definition, "dialog") =~ "Version 1"
    assert %{"version" => 1, "stages" => stages, "roles" => roles} = Jason.decode!(text(definition, "pre"))
    assert Enum.any?(stages, &(&1["id"] == "audit"))
    assert Enum.any?(roles, &(&1["id"] == "auditor"))

    rendered = render_workflow(model, %{run: run(true, "running"), recent: recent})
    assert rendered |> Floki.find(".event-time") |> Enum.map(&Floki.text/1) == ["18:50", "Saved time unavailable", ""]

    declared = FactoryWorkflow.present(specialist_report(), true, nil, "role-planner")
    assert %{agent: %{label: "Planner", status_label: "No activity reported", instance: nil}} = declared
    attrs = %{model: declared, search: "planner", recent: [], trace: "summary", inspection: true}
    roles = render_component(&FactoryWorkflow.directory/1, attrs) |> Floki.parse_fragment!()
    assert text(roles, ".agent-card-defined") =~ "No activity reported"
    assert text(roles, ".agent-card-defined") =~ "Decision record"
    assert text(roles, "#factory-inspector") =~ "Expected output"
    assert Floki.find(roles, "[aria-label='Session agents']") == []
  end

  test "loading, unavailable, stale, idle and saved legacy evidence are distinguishable" do
    blank = FactoryWorkflow.present(nil, false, nil, nil)
    assert %{stage: nil, agent: nil, waits: [], result: nil} = blank

    for {fresh, map_message, runtime} <- [
          {:loading, "Loading runtime snapshot…", "Loading"},
          {:unavailable, "Runtime snapshot unavailable", "Unavailable"},
          {:stale, "No active sessions", "Stale"},
          {:live, "No active sessions", "Live"}
        ] do
      rendered = render_workflow(blank, %{fresh: fresh})
      assert text(rendered, ".graph-empty") =~ map_message
      assert text(rendered, ".diag-badge") == runtime
    end

    payload = %{
      counts: %{running: 0, blocked: 0, retrying: 2},
      codex_totals: %{total_tokens: 150, seconds_running: 75.9},
      retrying: [
        %{issue_identifier: @issue, attempt: 3, due_at: @at, error: "Capacity unavailable"},
        %{issue_identifier: "FACTORY-13", attempt: 1, due_at: nil, error: nil}
      ],
      rate_limits: %{remaining: 5},
      queue_review: %{message: "Eligible work reviewed"}
    }

    idle = render_workflow(blank, %{payload: payload})
    assert text(idle, ".issue-line") == "Idle"
    assert text(idle, ".diagnostic-rows") =~ "1m 15s"
    assert text(idle, "#runtime-retry-list") =~ "Due time unavailable"
    assert text(idle, "#runtime-rate-limits") =~ "remaining: 5"

    legacy = render_workflow(blank, %{run: run(false, "waiting"), blocked: %{}, saved_stage: "Review", elapsed: "12m"})
    assert text(legacy, ".issue-line") =~ "Waiting for input"
    assert text(legacy, ".graph-empty") =~ "Workflow stages unreported"
    assert text(legacy, ".progress-detail") =~ "Saved checkpoint · Review"
    assert text(legacy, ".request-copy") =~ "Runtime waiting for input or approval"
    assert text(render_workflow(blank, %{run: run(true, "running")}), ".progress-detail") =~ "Waiting for a verified stage report"

    assigns = %{model: blank, search: "", recent: [], trace: "summary", inspection: false}
    directory = render_component(&FactoryWorkflow.directory/1, assigns)
    assert directory =~ "No session agents"
  end

  test "the bound coordinator can be inspected before any specialist is observed" do
    report = %{coordinator_id: "root-thread", agents: []}
    model = FactoryWorkflow.present(report, true, nil, "root-thread")
    assert [%{id: "root-thread", role: "coordinator", label: "Coordinator"}] = model.agents
    rendered = render_workflow(model, %{run: run(true, "running"), inspection: true})
    assert text(rendered, ".roster-count") == "1"
    assert text(rendered, ".roster-agent[aria-pressed=true]") =~ "Session active"
    assert text(rendered, "#factory-inspector") =~ "Runs this Codex session"

    assert %{agent: %{status_label: "Recorded"}} = FactoryWorkflow.present(report, false, nil, "root-thread")
    assert %{agents: []} = FactoryWorkflow.present(%{roles: []}, true, nil, nil)
  end

  test "numbered and written replies require an explicit fresh choice or draft in the authorized browser" do
    numbered = FactoryRequests.present(request())
    fresh = render_request(numbered)
    assert text(fresh, "dialog") =~ "Workshop · #{@issue}"
    assert text(fresh, ".recommended") == "Recommended"
    assert text(fresh, ".decision-options") =~ List.last(@options).description
    assert Floki.find(fresh, "input[type=radio][checked]") == []
    assert Floki.attribute(fresh, "input[type=radio][required]", "value") == ["1", "2"]
    assert Floki.attribute(fresh, "input[name=fingerprint]", "value") == [numbered.fingerprint]

    saving = render_request(numbered, %{draft: %{"answer" => "2"}, busy: :save_answer})
    assert Floki.attribute(saving, "input[type=radio][checked]", "value") == ["2"]
    assert text(saving, "[data-dialog-result]") == "Saving answer"
    assert Floki.find(saving, "button[type=submit][disabled]") != []

    written = FactoryRequests.present(request(%{kind: :written, status: :held, hold_id: "hold-1"}))
    assert written.action == "Answer question"
    writing = render_request(written, %{draft: %{"answer" => "Use the checkpoint."}, error: "Confirm your answer"})
    assert text(writing, "textarea") == "Use the checkpoint."
    assert Floki.attribute(writing, "textarea", "maxlength") == ["8000"]
    assert text(writing, "[data-dialog-result]") =~ "Confirm your answer"
    assert text(writing, "dialog") =~ "Save an answer to queue the next run."

    stale = render_request(numbered, %{fresh: false})
    assert text(stale, "[data-dialog-result]") =~ "Reopen the current request before acting."
    assert Floki.find(stale, "form") == []
    readonly = render_request(numbered, %{writable: false})
    assert text(readonly, "dialog") =~ "Read-only · Use the local operator browser or paired Telegram."
    assert Floki.find(readonly, "form") == []

    disabled = FactoryRequests.present(request(%{answer_allowed: false}))
    assert disabled.action == "View request"
    assert text(render_request(disabled), "dialog") =~ "The runtime has not verified an eligible reply for this request."
  end

  test "held, queued, saved and received requests keep the verified receipt and explicit queue action" do
    browser_receipt = receipt("browser", "Free text answer")

    saved =
      request(%{
        kind: :written,
        status: :answer_saved,
        delivery: :held,
        hold_id: "hold-1",
        receipt: browser_receipt,
        queue_allowed: true
      })
      |> FactoryRequests.present()

    html = render_request(saved, %{intake: "Enabled", linear_state: "In Progress"})
    assert text(html, "[data-dialog-result]") == "Answer saved · Waiting for next run"
    assert text(html, "[data-receipt]") =~ "Local browser"
    assert text(html, "[data-receipt]") =~ browser_receipt.answer
    assert text(html, "[data-receipt]") =~ browser_receipt.id
    assert text(html, ".factory-request-facts") =~ "Enabled"
    assert text(html, ".factory-request-facts") =~ "In Progress"
    assert text(html, "button[phx-click=queue_request]") == "Queue next run"
    assert Floki.find(html, "form") == []

    queuing = render_request(saved, %{busy: :queue_request})
    assert text(queuing, "[data-dialog-result]") == "Queuing next run"
    assert Floki.find(queuing, "button[phx-click=queue_request][disabled]") != []
    assert Floki.find(render_request(saved, %{fresh: false}), "button[phx-click=queue_request]") == []

    for {status, delivery, label} <- [
          {:queued, :successor, "Next run queued"},
          {:answer_saved, :worker, "Answer saved · Waiting for worker"},
          {:acknowledged, :worker, "Reply received"}
        ] do
      projected = FactoryRequests.present(request(%{status: status, delivery: delivery, receipt: browser_receipt}))
      assert projected.label == label
      assert projected.action == "View request"
      rendered = render_request(projected)
      assert text(rendered, "[data-receipt]") =~ browser_receipt.id
      assert Floki.find(rendered, "form") == []
      assert Floki.find(rendered, "button[phx-click=queue_request]") == []
    end
  end

  test "Workpad history keeps the original operation and winning channel when the current question changes" do
    configure_raw_workflow()
    item = workpad()
    assert FactoryRequests.legacy(nil, []) == []
    assert FactoryRequests.present(nil) == nil
    assert [%{status: :open, answer_allowed: true, address: %{}, action: "Review decision"} = open] = FactoryRequests.legacy(item, [])
    assert [%{answer_allowed: false, address: nil}] = FactoryRequests.legacy(%{item | workpad_id: nil}, [])
    assert [%{answer_allowed: false, address: nil}] = FactoryRequests.legacy(item, [], "another-scope")

    saved =
      legacy_operation(%{
        request_id: open.request_id,
        revision: @at,
        workpad: :confirmed,
        queue: :confirmed,
        address: open.address
      })

    separate_revision =
      legacy_operation(%{
        revision: @finished,
        status: :unconfirmed,
        workpad: :pending,
        queue: :pending,
        receipt: nil
      })

    other_issue = %{saved | issue_id: "another-issue"}

    assert [%{status: :unconfirmed} = uncertain, %{status: :queued} = original] = FactoryRequests.legacy(item, [saved, separate_revision, other_issue])
    assert original.dom_id == open.dom_id
    assert original.fingerprint != open.fingerprint
    assert original.label == "Answer saved"
    assert uncertain.dom_id != original.dom_id
    assert [%{dom_id: id}] = FactoryRequests.legacy(%{item | state_type: "unstarted"}, [saved])
    assert id == original.dom_id

    html = render_request(original)
    assert text(html, "dialog") =~ "Saved Workpad"
    assert text(html, "[data-receipt]") =~ "Paired Telegram"
    assert text(html, "[data-receipt]") =~ "2. Wait for another review"
    assert text(html, ".factory-request-facts") =~ "Moved to Todo"
    assert text(html, ".factory-request-facts") =~ "Confirmed"

    pending = render_request(uncertain)
    assert text(pending, "[data-dialog-result]") == "Answer status unconfirmed"
    assert text(pending, "button[phx-click=check_answer]") == "Check answer status"
    assert text(pending, ".factory-request-facts") =~ "Confirmation pending"
    assert text(pending, ".factory-request-facts") =~ "Checking queue status"
    assert text(render_request(uncertain, %{busy: :check_answer}), "[data-dialog-result]") == "Checking answer status"
  end

  test "conflicted and unverified legacy results keep known evidence without promising tracker effects" do
    result =
      legacy_operation(%{status: :conflict, workpad: :changed, queue: :changed, receipt: receipt(nil, "2")})
      |> FactoryRequests.present()

    conflicted = render_request(result)
    assert text(conflicted, "[data-dialog-result]") == "Answer saved · Workpad changed"
    assert text(conflicted, "[data-receipt]") =~ "Source unavailable"
    assert text(conflicted, ".factory-request-facts") =~ "Changed after the saved answer"
    assert text(conflicted, ".factory-request-facts") =~ "Tracker changed after the saved answer"

    for {status, label} <- [
          {:conflict, "The Workpad changed"},
          {:checking, "Checking answer status"},
          {:answer_saved, "Answer saved"},
          {:unsupported, "Waiting for a reply"}
        ] do
      unknown =
        legacy_operation(%{status: status, workpad: nil, queue: nil, receipt: nil})
        |> FactoryRequests.present()
        |> render_request()

      assert text(unknown, "[data-dialog-result]") == label
      assert text(unknown, ".factory-request-facts") =~ "Confirmation unavailable"
      assert text(unknown, ".factory-request-facts") =~ "No confirmed transition"
    end
  end

  defp enter(state, stage, at \\ @at), do: WorkflowReporting.report(state, %{"type" => "stage_enter", "stage" => stage}, at)

  defp finish(state, id, outcome) do
    report = %{"type" => "stage_finish", "occurrence_id" => id, "outcome" => outcome}
    report = if outcome == "failed", do: Map.put(report, "reason", "The inventory check failed."), else: report
    WorkflowReporting.report(state, report, @finished)
  end

  defp report_result({stage, outcome, label}, state) do
    {:ok, state, %{"occurrence_id" => id}, _} = enter(state, stage)
    {:ok, state, _, _} = finish(state, id, outcome)
    {{stage, id, label}, state}
  end

  defp definition do
    %{
      "version" => 1,
      "roles" => [role("auditor", "Auditor"), role("product-manager", "Product manager"), role("planner", "Planner")],
      "stages" => Enum.map(~w(plan verify audit deliver untouched), &%{"id" => &1, "label" => String.capitalize(&1), "team" => ["auditor"]})
    }
  end

  defp role(id, label), do: %{"id" => id, "label" => label, "group" => "Review", "color" => "purple", "description" => "Review the delivery evidence", "output" => "Decision record"}

  defp specialist_report do
    agents = [
      {"auditor-aaaa1111", "auditor", "working"},
      {"auditor-bbbb2222", "auditor", "completed"},
      {"product-manager", "product-manager", "working"},
      {"tool-starting", nil, "pending"},
      {"tool-idle", nil, "idle"},
      {"tool-feedback", nil, "waiting"},
      {"tool-failed", nil, "failed"},
      {"tool-interrupted", nil, "interrupted"},
      {"tool-unreported", nil, nil}
    ]

    saved =
      Map.merge(definition(), %{
        "coordinator_id" => "coordinator",
        "current_occurrence_id" => "current-audit",
        "occurrences" => [%{"id" => "current-audit", "stage_id" => "audit", "entered_at" => @at, "finished_at" => nil, "outcome" => nil}],
        "agents" => Enum.map(agents, fn {id, role, status} -> %{"id" => id, "role" => role, "status" => status, "parent_id" => "coordinator"} end),
        "waits" => [wait("audit-wait", "auditor-aaaa1111", "product-manager", "open"), wait("prior-wait", "product-manager", "coordinator", "resolved")]
      })

    {:ok, report} = WorkflowReporting.restore(saved)
    report
  end

  defp wait(id, from, to, status) do
    %{
      "id" => id,
      "revision" => "revision-1",
      "occurrence_id" => "current-audit",
      "requester_id" => from,
      "responder_id" => to,
      "question" => "Confirm the intended recovery path for this issue.",
      "status" => status
    }
  end

  defp render_workflow(model, overrides) do
    attrs = %{
      model: model,
      run: nil,
      runs: [%{key: "live", issue_identifier: @issue, label: "Live"}],
      run_key: "live",
      fresh: :live,
      request: nil,
      recent: [],
      inspection: false,
      trace: "summary",
      base: "/factory",
      payload: nil,
      elapsed: nil,
      saved_stage: nil,
      blocked: nil,
      holds: 0
    }

    render_component(&FactoryWorkflow.workflow/1, Map.merge(attrs, overrides)) |> Floki.parse_fragment!()
  end

  defp render_request(request, overrides \\ %{}) do
    attrs = %{
      request: request,
      project: "Workshop",
      writable: true,
      fresh: true,
      intake: nil,
      linear_state: nil,
      busy: nil,
      error: nil,
      draft: %{}
    }

    render_component(&FactoryRequests.request_dialog/1, Map.merge(attrs, overrides)) |> Floki.parse_fragment!()
  end

  defp run(live, status), do: %{live: live, status: status, issue_identifier: @issue, attempt_id: "attempt-12"}

  defp request(overrides \\ %{}) do
    Map.merge(
      %{
        kind: :decision,
        issue_id: "issue-12",
        identifier: @issue,
        request_id: "request-12",
        revision: "revision-1",
        address: "address-12",
        attempt_id: "attempt-12",
        requester: "Coordinator",
        responder: "Owner",
        question: "How should the project resume work?",
        options: @options,
        recommended: "1",
        answer_allowed: true,
        status: :open
      },
      overrides
    )
  end

  defp receipt(source, answer), do: %{id: "receipt-1", source: source, answer: answer, recorded_at: @at}

  defp legacy_operation(overrides) do
    request(
      Map.merge(
        %{
          kind: :legacy,
          revision: @at,
          operation_id: "operation-12",
          receipt: receipt("telegram", "2"),
          answer_allowed: false,
          status: :queued
        },
        overrides
      )
    )
  end

  defp workpad do
    decision = %{id: "resume-work", question: "How should the project resume work?", options: @options, recommended: "1"}
    body = "Decision status: waiting for owner\n\n```symphony-decision\n#{Jason.encode!(decision)}\n```\n"
    {:ok, parsed} = OperatorDecision.parse(body)

    %{
      id: "issue-12",
      identifier: @issue,
      state_type: "backlog",
      comments_incomplete: false,
      decision: parsed,
      revision: @at,
      workpad_updated_at: @at,
      workpad_id: "workpad-12",
      workpad: body
    }
  end

  defp configure_raw_workflow do
    state = :sys.get_state(WorkflowStore)
    previous = Application.fetch_env(:symphony_elixir, :workflow_file_path)
    {:ok, root} = PathSafety.canonicalize(Path.join(System.tmp_dir!(), "factory-requests-#{System.unique_integer([:positive])}"))
    File.mkdir_p!(root)
    workflow = Path.join(root, "WORKFLOW.md")

    on_exit(fn ->
      case previous do
        {:ok, path} -> Workflow.set_workflow_file_path(path)
        :error -> Application.delete_env(:symphony_elixir, :workflow_file_path)
      end

      :sys.replace_state(WorkflowStore, fn _ -> state end)
      File.rm_rf!(root)
    end)

    TestSupport.write_workflow_file!(workflow, workspace_root: root, tracker_endpoint: "http://127.0.0.1:1/graphql")
    Workflow.set_workflow_file_path(workflow)
    :ok = WorkflowStore.force_reload()
  end

  defp text(html, selector), do: html |> Floki.find(selector) |> Floki.text() |> String.trim()
end
