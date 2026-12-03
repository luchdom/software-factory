defmodule SymphonyElixirWeb.FactoryCatalogueLive do
  @moduledoc false

  use Phoenix.LiveView, layout: false

  import SymphonyElixirWeb.FactoryComponents
  alias SymphonyElixirWeb.{FactoryAnalytics, FactoryBoard, FactoryRequests, FactorySettings, FactoryWorkflow}

  @stages [
    %{id: "plan", label: "Plan"},
    %{id: "clarify", label: "Clarify"},
    %{id: "task", label: "Break down tasks"},
    %{id: "audit", label: "Readiness audit"},
    %{id: "build", label: "Implementation"},
    %{id: "acceptance", label: "Acceptance"},
    %{id: "review", label: "Code review"},
    %{id: "document", label: "Documentation"},
    %{id: "deliver", label: "Delivery"}
  ]

  @occurrences Enum.map(
                 [
                   %{id: "demo-plan", stage_id: "plan", outcome: "completed"},
                   %{id: "demo-clarify", stage_id: "clarify", outcome: "skipped"},
                   %{id: "demo-task", stage_id: "task", outcome: "completed"},
                   %{id: "demo-review", stage_id: "review", outcome: "interrupted"},
                   %{id: "demo-build", stage_id: "build", outcome: "blocked", reason: "The printer model is still unconfirmed."},
                   %{id: "demo-acceptance-1", stage_id: "acceptance", outcome: "failed"},
                   %{
                     id: "demo-acceptance-2",
                     stage_id: "acceptance",
                     outcome: "failed",
                     reason: "An order with no station assignment never reached the warehouse queue.",
                     next_action: "Fix the routing fallback and rerun the acceptance scenario."
                   },
                   %{id: "demo-audit", stage_id: "audit", outcome: nil, finished_at: nil}
                 ],
                 &Map.merge(%{entered_at: "2026-11-18T15:00:00Z", finished_at: "2026-11-18T15:30:00Z"}, &1)
               )

  @decision %{
    kind: :numbered,
    issue_id: "demo-unit",
    identifier: "DEMO-104",
    request_id: "demo-decision",
    revision: "1",
    status: :open,
    answer_allowed: true,
    question: "Which part of the warehouse routing change should this release include?",
    options: [
      %{id: "1", label: "Keep the current release scope", description: "Ship the verified warehouse routing first."},
      %{id: "2", label: "Include station overrides", description: "Extend verification to account-specific routing."},
      %{id: "3", label: "Hold the release", description: "Wait for the station mapping before releasing."}
    ],
    recommended: "1"
  }

  @board_examples [
    %{
      id: "demo-ready",
      identifier: "DEMO-103",
      title: "Update the printer checklist",
      state: "Backlog",
      state_type: "backlog",
      priority: 3,
      stage: nil,
      milestone: nil,
      attention: false,
      revision: "ready"
    },
    %{
      id: "demo-unit",
      identifier: "DEMO-104",
      title: "Confirm warehouse routing",
      state: "In Progress",
      state_type: "started",
      priority: 2,
      stage: nil,
      milestone: nil,
      attention: true,
      revision: "decision"
    }
  ]

  @written %{
    kind: :written,
    issue_id: "demo-unit",
    identifier: "DEMO-104",
    request_id: "demo-written",
    revision: "1",
    status: :open,
    answer_allowed: true,
    question: "What is the warehouse name for the new warehouse printer?"
  }

  @roles [
    %{id: "auditor", label: "Auditor", group: "Verification", description: "Check that tasks cover the acceptance criteria.", output: "Publish readiness findings."},
    %{id: "product-manager", label: "Product manager", group: "Product", description: "Record the requested scope and acceptance criteria.", output: "Publish the product decision."}
  ]

  @managed_settings_example %{
    revision: 1,
    csrf: "catalogue",
    profiles: [%{id: "demo", name: "Demo project", repository: "/Users/operator/dev/demo", intake_owner: "symphony", linear_name: "Demo project"}],
    connections: [%{id: "demo-linear", name: "Demo Linear"}],
    active: nil,
    transition: nil,
    telegram: %{configured: true, profile: "demo", available: true, message: "The shared Telegram receiver is online."}
  }

  @session_fixture %{
    stages: @stages,
    occurrences: @occurrences,
    current_occurrence_id: "demo-audit",
    coordinator_id: "session-root",
    roles: @roles ++ [%{id: "qa", label: "QA"}],
    agents: [
      %{id: "auditor-a", role: "auditor", status: "waiting"},
      %{id: "pm-a", role: "product-manager", status: "working"},
      %{id: "qa-a", role: "qa", status: "completed"},
      %{id: "qa-b", role: "qa", status: "working"}
    ],
    waits: []
  }

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       example: "populated",
       external_confirm: false,
       external_run: %{
         id: "1706f2a4-6829-421b-beea-aab3ac67adbe",
         issue: "DEMO-104",
         phase: "delivery",
         stage: "Code review",
         role: "Staff Engineer",
         held: false,
         summary: "Reviewing the warehouse routing change."
       },
       inspection: "audit",
       modal: nil,
       request: FactoryRequests.present(@decision),
       written: FactoryRequests.present(@written),
       inspected_role: nil,
       search: "",
       trace: "summary",
       period: 7,
       request_error: nil,
       draft: %{},
       workflow_example: workflow_example("populated"),
       workflow_feedback: %{},
       demo_moved: false
     )}
  end

  @impl true
  def handle_params(_params, uri, socket) do
    base = if String.starts_with?(URI.parse(uri).path || "", "/factory"), do: "/factory", else: ""
    {:noreply, assign(socket, :base, base)}
  end

  @impl true
  def handle_event("example", %{"example" => example}, socket) when example in ~w(loading empty populated stale) do
    view = workflow_example(example)
    {:noreply, assign(socket, example: example, workflow_example: view, workflow_feedback: %{}, demo_moved: false)}
  end

  def handle_event("save_workflow_settings", %{"linear_project" => board, "promote_backlog" => promote}, socket) do
    if Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,47}\z/, board) do
      current = socket.assigns.workflow_example
      example = %{current | status: :ready, board: board, promote_backlog: promote == "true", message: nil}
      {:noreply, assign(socket, workflow_example: example, workflow_feedback: %{success: "Example settings saved."})}
    else
      {:noreply, assign(socket, :workflow_feedback, %{error: "Enter a valid Linear project slug ID."})}
    end
  end

  def handle_event("move_board_issue", %{"id" => "demo-ready", "revision" => "ready"}, %{assigns: %{example: "populated"}} = socket),
    do: {:noreply, assign(socket, :demo_moved, true)}

  def handle_event("open_board_request", %{"issue" => "DEMO-104"}, socket),
    do: {:noreply, assign(socket, modal: {:request, socket.assigns.request}, request_error: nil, draft: %{})}

  def handle_event("inspect_stage", %{"id" => id}, socket), do: {:noreply, assign(socket, inspection: id, trace: "summary")}
  def handle_event("inspect_agent", %{"id" => "role-" <> _ = id}, socket), do: {:noreply, assign(socket, :inspected_role, id)}
  def handle_event("inspect_agent", %{"id" => id}, socket), do: {:noreply, assign(socket, :inspection, id)}
  def handle_event("agent_search", %{"search" => search}, socket), do: {:noreply, assign(socket, :search, search)}
  def handle_event("follow", _params, socket), do: {:noreply, assign(socket, inspected_role: nil, inspection: nil, trace: "summary")}
  def handle_event("trace", %{"tab" => tab}, socket) when tab in ~w(summary activity plan), do: {:noreply, assign(socket, :trace, tab)}

  def handle_event("open_request", %{"id" => id}, socket) do
    request = if id == socket.assigns.written.dom_id, do: socket.assigns.written, else: socket.assigns.request
    {:noreply, assign(socket, modal: {:request, request}, request_error: nil, draft: %{})}
  end

  def handle_event("ask_external_stop", _params, socket), do: {:noreply, assign(socket, :external_confirm, true)}
  def handle_event("cancel_external_stop", _params, socket), do: {:noreply, assign(socket, :external_confirm, false)}

  def handle_event("external_run", %{"action" => action}, socket) when action in ["stop", "resume-run"],
    do: {:noreply, socket |> assign(:external_confirm, false) |> update(:external_run, &%{&1 | held: action == "stop"})}

  def handle_event("open_issue", _params, socket), do: {:noreply, assign(socket, :modal, :issue)}
  def handle_event("close_request", _params, socket), do: {:noreply, assign(socket, modal: nil, draft: %{})}
  def handle_event("close", _params, socket), do: {:noreply, assign(socket, :modal, nil)}

  def handle_event("save_answer", %{"answer" => answer}, %{assigns: %{modal: {:request, request}}} = socket) do
    if String.trim(answer) == "" do
      {:noreply, assign(socket, :request_error, "Enter an answer before saving.")}
    else
      receipt = %{id: "fixture-receipt", answer: answer, source: "browser", recorded_at: "2026-11-18T15:30:00Z"}

      request =
        request
        |> Map.put(:receipt, receipt)
        |> Map.put(:status, :answer_saved)
        |> FactoryRequests.present()

      {:noreply, assign(socket, modal: {:request, request}, request_error: nil, draft: %{})}
    end
  end

  def handle_event("request_draft", params, socket), do: {:noreply, assign(socket, :draft, Map.take(params, ["answer"]))}

  def handle_event("select_period", %{"period" => period}, socket) when period in ["7", "14"],
    do: {:noreply, assign(socket, :period, String.to_integer(period))}

  @impl true
  def render(assigns) do
    populated? = assigns.example in ["populated", "stale"]
    report = if populated?, do: @session_fixture
    issues = catalogue_issues(populated?, assigns.demo_moved)
    blockers = %{"demo-unit" => "Waiting for owner"}
    board = FactoryBoard.present(%{issues: issues}, %{}, "board", "", "", blockers)

    assigns =
      assign(assigns,
        session: FactoryWorkflow.present(report, populated?, assigns.inspection, assigns.inspection),
        managed_settings_example: @managed_settings_example,
        board_example: board,
        board_blockers: blockers,
        directory: FactoryWorkflow.present(%{roles: @roles}, false, nil, assigns.inspected_role),
        analytics: analytics_fixture(assigns.period)
      )

    ~H"""
    <.shell id="factory-catalogue" base={@base} view={:catalogue} title="Design system" context="Symphony Software Factory · Fixture data" counts={%{running: 2, blocked: 1}} intake="Intake enabled">
      <:scope>
        <form phx-change="example" class="filter-select">
          <label for="factory-example" class="sr-only">Example state</label>
          <select id="factory-example" name="example">
            <option :for={example <- ~w(loading empty populated stale)} value={example} selected={@example == example}>{String.capitalize(example)}</option>
          </select>
        </form>
      </:scope>
      <span id="catalogue-draft-scope" phx-hook="FactoryDraftScope" data-owner-draft-scope="catalogue" hidden></span>
      <div class="view">
        <p :if={@example == "stale"} class="notice factory-status-banner" role="status">Snapshot stale · Showing the last retained update</p>
        <section class="metric-strip" aria-label="Runtime metrics">
          <.metric label="Running" value={example_value(@example, 2)} icon="activity" note="Current sessions" />
          <.metric label="Blocked workers" value={example_value(@example, 1)} icon="handoff" note="Codex input or approval" />
          <.metric label="Retrying" value={example_value(@example, 0)} icon="clock" note="Retry queue" />
          <.metric label="Total tokens" value={example_value(@example, 40200)} icon="token" note="Recorded by the runtime" />
        </section>
        <section class="session-panel">
          <div class="panel session-work">
            <header class="panel-head session-head"><h2>Session workflow</h2><span class="map-mode">Fixture data</span></header>
            <.request_strip :if={@example in ["populated", "stale"]} request={@request} />
            <FactoryWorkflow.stage_summary result={@session.result} />
            <div class="map-column">
              <.stage_grid stages={@session.stages} inspector_id="catalogue-session-inspector"
                selected={@session.stage && @session.stage.id} empty={if @example == "loading", do: "Loading runtime snapshot…", else: "No active sessions"} />
            </div>
          </div>
          <aside class="panel session-agents">
            <div class="panel-head"><h2>Session agents</h2><span class="roster-count">{length(@session.agents)}</span></div>
            <div class="agent-rows"><.agent_row :for={agent <- @session.agents} agent={agent} selected={@inspection} /></div>
          </aside>
          <FactoryWorkflow.inspector id="catalogue-session-inspector" model={@session} recent={[]} trace={@trace} inspection={!!@inspection}
            empty_label={if @example == "loading", do: "Loading session…", else: "No session selected."} />
        </section>
        <.external_session control={%{available: @example != "stale", revision: 1,
            run: if(@example == "populated", do: @external_run),
            next_action: if(@external_run.held, do: "Resume this run to continue.", else: "Confirm the reviewed commit.")}}
          confirming={@external_confirm && @example == "populated"} writable={@example == "populated"} />
        <section id="catalogue-buttons" class="panel settings-sample" aria-labelledby="catalogue-buttons-title">
          <h2 id="catalogue-buttons-title">Buttons</h2>
          <h3>Dashboard actions</h3>
          <div class="manager-actions">
            <button type="button" class="button button-dashboard button-primary">Add project</button>
            <button type="button" class="button button-dashboard"><.icon name="arrow" size={15} />Open dashboard</button>
          </div>
          <h3>Form actions</h3>
          <div class="manager-actions">
            <button type="button" class="button button-form button-primary">Save name</button>
            <button type="button" class="button button-form">Cancel</button>
          </div>
          <h3>Pending and disabled</h3>
          <div class="manager-actions">
            <button type="button" class="button button-form button-primary" disabled aria-busy="true">Saving name…</button>
            <button type="button" class="button button-form" disabled>Validate</button>
          </div>
          <h3>Text and icon actions</h3>
          <div class="manager-actions">
            <button type="button" class="text-action">Manage Linear connections</button>
            <button type="button" class="icon-button" aria-label="Example settings"><.icon name="settings" size={17} /></button>
          </div>
          <h3>Intake</h3>
          <div class="manager-actions">
            <button type="button" class="intake-button" data-state="open"><.icon name="pause" size={13} />Pause intake</button>
            <button type="button" class="intake-button" data-state="paused"><.icon name="play" size={13} />Resume intake</button>
            <button type="button" class="intake-button" data-state="open" disabled aria-busy="true"><.icon name="pause" size={13} />Pausing…</button>
            <button type="button" class="intake-button" data-state="paused" disabled aria-busy="true"><.icon name="play" size={13} />Resuming…</button>
          </div>
          <h3>Destructive actions</h3>
          <div class="issue-run">
            <div class="manager-actions">
              <button type="button" class="button issue-stop">Stop current run</button>
              <button type="button" class="button issue-stop-confirm">Confirm stop</button>
            </div>
          </div>
        </section>
        <FactorySettings.workflow_alert workflow={@workflow_example} href="#catalogue-workflow-settings" />
        <section id="catalogue-workflow-settings" class="panel settings-sample" tabindex="-1">
          <h2>Workflow settings</h2>
          <FactorySettings.workflow_form current={@workflow_example} form={@workflow_example}
            writable={@example != "loading"} token="catalogue" feedback={@workflow_feedback} />
        </section>
        <section id="catalogue-managed-settings" class="view" aria-labelledby="catalogue-managed-settings-title">
          <h2 id="catalogue-managed-settings-title">Managed Settings</h2>
          <FactorySettings.managed_settings tab="projects" example={@managed_settings_example} />
        </section>
        <section aria-label="Board action examples" class="view">
          <h2>Board actions</h2>
          <p :if={@demo_moved} class="notice" role="status">DEMO-103 moved to Todo.</p>
          <FactoryBoard.lanes lanes={@board_example.lanes} blockers={@board_blockers}
            decisions={%{"demo-unit" => "Review decision"}} movable={%{"demo-ready" => !@demo_moved}}
            move_enabled={@example == "populated"} />
        </section>
        <section class="panel">
          <div class="panel-head"><h2>Issues and evidence</h2></div>
          <div class="table-wrap" role="region" aria-label="Example issues" tabindex="0">
            <table>
              <thead><tr><th scope="col">Issue</th><th scope="col">Linear status</th></tr></thead>
              <tbody>
                <tr>
                  <td><button type="button" class="text-action board-row-title" phx-click="open_issue" aria-haspopup="dialog">DEMO-104 · Warehouse routing</button></td>
                  <td><.status state="waiting" label="Backlog" /></td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
        <section class="panel">
          <div class="panel-head"><h2>Written question</h2></div>
          <.request_strip request={@written} />
        </section>
        <section class="view">
          <div class="directory-tools"><h2>Agent definitions</h2></div>
          <FactoryWorkflow.directory model={@directory} search={@search} recent={[]} trace={@trace} inspection={!!@inspected_role} />
        </section>
        <section class="view">
          <div class="board-tools catalogue-analytics-head"><h2>Analytics examples</h2>
            <form id="catalogue-period-form" class="filter-select" phx-change="select_period">
              <label class="sr-only" for="catalogue-period">Example analytics period</label>
              <select id="catalogue-period" name="period">
                <option selected={@period == 7} value="7">Last 7 UTC dates</option>
                <option selected={@period == 14} value="14">Last 14 UTC dates</option>
              </select>
            </form>
          </div>
          <FactoryAnalytics.analytics metrics={@analytics} period={@period} />
        </section>
        <.dialog :if={@modal == :issue} id="catalogue-issue" title="Issue details" type="issue" close="close">
          <div class="issue-sheet">
            <div class="issue-identity"><p class="issue-key mono">DEMO-104</p><h3 class="issue-title">Warehouse routing</h3></div>
            <article class="issue-checkpoint"><h4>Saved checkpoint</h4><p>Operator decision requested before the browser test.</p></article>
            <.evidence id="catalogue-evidence" label="Verification output" icon="check-circle">
              <p class="issue-empty">This fixture has no saved verification receipt.</p>
            </.evidence>
          </div>
        </.dialog>
        <FactoryRequests.request_dialog :if={match?({:request, _}, @modal)} request={elem(@modal, 1)} project="Example factory"
          writable={true} fresh={true} error={@request_error} draft={@draft} />
      </div>
    </.shell>
    """
  end

  defp catalogue_issues(false, _moved), do: []
  defp catalogue_issues(true, false), do: @board_examples

  defp catalogue_issues(true, true) do
    [ready, blocked] = @board_examples
    [%{ready | state: "Todo", state_type: "unstarted"}, blocked]
  end

  defp workflow_example(example) do
    ready = %{
      status: :ready,
      board: "demo-stockroom-123",
      pinned_board: "demo-stockroom-123",
      promote_backlog: true,
      revision: "demo",
      message: nil,
      editable: true
    }

    case example do
      "empty" -> %{ready | status: :missing, board: nil, pinned_board: nil, promote_backlog: false, message: "Create .ai/workflow.json to start issue pickup."}
      "stale" -> %{ready | status: :invalid, promote_backlog: false, message: "Fix .ai/workflow.json to resume issue pickup."}
      _ -> ready
    end
  end

  defp analytics_fixture(period) do
    days = Enum.map((period - 1)..0//-1, &fixture_day/1)

    %{
      health: :ok,
      code: nil,
      collection_started_at: "2026-11-15T00:00:00Z",
      coverage_through: "2026-11-18T16:30:00Z",
      days: days,
      totals: %{
        input_tokens: 9_000,
        output_tokens: 2700,
        completed: 5,
        failed: 0,
        interrupted: 1,
        finished: 6,
        median_duration_seconds: 18.5,
        success_rate: 5 / 6
      },
      undated_interruptions: [%{last_activity_at: "2026-11-17T23:58:00Z", recovered_at: "2026-11-18T00:05:00Z"}]
    }
  end

  defp fixture_day(offset) do
    date = ~D[2026-11-18] |> Date.add(-offset) |> Date.to_iso8601()
    Map.put(fixture_readings(offset), :date, date)
  end

  defp fixture_readings(offset) when offset > 3 do
    %{coverage: :missing, input_tokens: nil, output_tokens: nil, completed: nil, failed: nil, interrupted: nil}
  end

  defp fixture_readings(offset) do
    %{
      coverage: if(offset == 0, do: :partial, else: :complete),
      input_tokens: offset * 1500,
      output_tokens: offset * 450,
      completed: min(offset, 2),
      failed: 0,
      interrupted: if(offset == 2, do: 1, else: 0)
    }
  end

  defp example_value("loading", _value), do: nil
  defp example_value("empty", _value), do: 0
  defp example_value(_, value), do: value
end
