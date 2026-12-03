defmodule SymphonyElixirWeb.FactoryWorkflow do
  @moduledoc false

  use Phoenix.Component

  import SymphonyElixirWeb.FactoryComponents

  alias Phoenix.LiveView.JS

  @problem_outcomes ~w(failed interrupted blocked)
  @verification_statuses %{"running" => "Running", "passed" => "Passed", "failed" => "Failed", "blocked" => "Blocked", "interrupted" => "Interrupted"}

  @spec present(map() | nil, boolean(), String.t() | nil, String.t() | nil) :: map()
  def present(report, live?, pinned_stage, pinned_agent) do
    report = report || %{}
    occurrences = Map.get(report, :occurrences, [])
    current = report[:current_occurrence_id]
    roles = Map.new(Map.get(report, :roles, []), &{&1.id, &1})
    specialists = Map.get(report, :agents, [])
    raw_agents = session_threads(report[:coordinator_id], specialists)
    waits = if live?, do: Enum.filter(Map.get(report, :waits, []), &(&1.status == "open")), else: []
    names = Map.new(raw_agents, &{&1.id, agent_definition(&1, roles).label})
    role_counts = Enum.frequencies_by(specialists, & &1.role)

    agents = observed_agents(raw_agents, roles, names, role_counts, waits, live?)
    stages = stage_observations(Map.get(report, :stages, []), occurrences, current, live?)

    current_stage =
      Enum.find(stages, &(&1.state == "working")) ||
        case List.last(occurrences) do
          nil -> nil
          last -> Enum.find(stages, &(&1.id == last.stage_id))
        end

    definitions = role_definitions(Map.get(report, :roles, []), role_counts, pinned_agent)

    selected_agent = Enum.find(agents ++ definitions, &(&1.id == pinned_agent))
    selected_stage = if pinned_stage, do: Enum.find(stages, &(&1.id == pinned_stage)), else: current_stage
    latest_result = Enum.find(Enum.reverse(occurrences), &is_binary(&1.outcome))

    %{
      report: report,
      stages: stages,
      agents: agents,
      definitions: definitions,
      stage: selected_stage,
      agent: selected_agent,
      current_stage: current_stage,
      result: stage_notice(latest_result, stages),
      verification: verification_view(report, live?),
      waits:
        Enum.map(waits, fn wait ->
          Map.merge(wait, %{
            dom_id: "agent-#{wait.id}",
            label: "#{actor_name(names, wait.requester_id)} is waiting for #{actor_name(names, wait.responder_id)}",
            requester: actor_name(names, wait.requester_id),
            responder: actor_name(names, wait.responder_id),
            tone: "agent",
            icon: "handoff",
            action: "View request"
          })
        end)
    }
  end

  defp session_threads(id, specialists) when is_binary(id), do: [%{id: id, role: "coordinator", status: :coordinator} | specialists]
  defp session_threads(_unbound, specialists), do: specialists

  defp observed_agents(raw_agents, roles, names, role_counts, waits, live?) do
    Enum.map(raw_agents, fn agent ->
      wait = Enum.find(waits, &(&1.requester_id == agent.id))
      definition = agent_definition(agent, roles)
      {state, status} = agent_status(agent.status, live?, wait && actor_name(names, wait.responder_id))

      Map.merge(agent, %{
        label: names[agent.id],
        state: state,
        status_label: status,
        instance: if(Map.get(role_counts, agent.role, 0) > 1 or is_nil(agent.role), do: String.slice(agent.id, -8, 8)),
        group: definition[:group] || if(is_nil(agent.role), do: "Role unreported"),
        description: definition[:description],
        output: definition[:output]
      })
    end)
  end

  defp stage_observations(stages, occurrences, current, live?) do
    Enum.map(stages, fn stage ->
      history = Enum.filter(occurrences, &(&1.stage_id == stage.id))
      occurrence = List.last(history)
      {state, result} = stage_result(occurrence, current, live?)
      Map.merge(stage, %{state: state, result: result, occurrence: occurrence, history: Enum.reverse(history)})
    end)
  end

  defp role_definitions(roles, role_counts, pinned_agent) do
    roles
    |> Enum.filter(&("role-#{&1.id}" == pinned_agent or !Map.has_key?(role_counts, &1.id)))
    |> Enum.map(fn role ->
      %{
        id: "role-#{role.id}",
        role: role.id,
        label: role.label,
        group: role.group,
        description: role.description,
        output: role.output,
        state: "unknown",
        status_label: if(Map.has_key?(role_counts, role.id), do: "Role definition", else: "No activity reported"),
        instance: nil,
        defined: true
      }
    end)
  end

  defp actor_name(names, id), do: Map.get(names, id, "Coordinator")

  defp agent_definition(%{status: :coordinator}, _roles),
    do: %{label: "Coordinator", group: "Session", description: "Runs this Codex session and delegates work to specialists."}

  defp agent_definition(agent, roles), do: Map.get(roles, agent.role, %{label: "Verified specialist"})

  defp stage_result(nil, _current, _live?), do: {"unknown", "Unreported"}
  defp stage_result(%{outcome: "completed"}, _current, _live?), do: {"complete", "Completed"}
  defp stage_result(%{outcome: "skipped"}, _current, _live?), do: {"skipped", "Skipped"}
  defp stage_result(%{outcome: "failed"}, _current, _live?), do: {"failed", "Failed"}
  defp stage_result(%{outcome: "interrupted"}, _current, _live?), do: {"interrupted", "Interrupted"}
  defp stage_result(%{outcome: "blocked"}, _current, _live?), do: {"waiting", "Blocked"}
  defp stage_result(%{id: id}, id, true), do: {"working", "Current"}
  defp stage_result(_occurrence, _current, _live?), do: {"unknown", "Outcome unreported"}

  defp agent_status(_status, true, wait_for) when is_binary(wait_for), do: {"waiting", "Waiting for " <> wait_for}
  defp agent_status(:coordinator, true, _wait), do: {"working", "Session active"}
  defp agent_status(:coordinator, false, _wait), do: {"unknown", "Recorded"}
  defp agent_status("completed", _live?, _wait), do: {"complete", "Complete"}
  defp agent_status("failed", _live?, _wait), do: {"failed", "Failed"}
  defp agent_status("interrupted", _live?, _wait), do: {"interrupted", "Interrupted"}
  defp agent_status("working", true, _wait), do: {"working", "Working"}
  defp agent_status("idle", true, _wait), do: {"idle", "Idle"}
  defp agent_status("waiting", true, _wait), do: {"waiting", "Waiting for feedback"}
  defp agent_status("pending", true, _wait), do: {"unknown", "Starting"}
  defp agent_status(_, _, _), do: {"unknown", "Unreported"}

  defp stage_notice(nil, _stages), do: nil

  defp stage_notice(occurrence, stages) do
    stage = Enum.find(stages, &(&1.id == occurrence.stage_id))
    {state, result} = stage_result(occurrence, nil, false)
    %{id: occurrence.id, text: "#{(stage && stage.label) || occurrence.stage_id} · #{result}", state: state, occurrence: occurrence}
  end

  attr(:result, :map, default: nil)
  attr(:evidence_path, :string, default: nil)

  @spec stage_summary(map()) :: Phoenix.LiveView.Rendered.t()
  def stage_summary(assigns) do
    assigns = assign(assigns, :problem, outcome_problem?(assigns.result && assigns.result.occurrence))

    ~H"""
    <section :if={@problem} class="factory-stage-problem"
      id="factory-stage-problem" aria-label="Latest reported stage outcome" data-state={@result.state}>
      <h3>{@result.text}</h3>
      <.stage_explanation occurrence={@result.occurrence} evidence_path={@evidence_path} />
    </section>
    """
  end

  attr(:occurrence, :map, default: nil)
  attr(:evidence_path, :string, default: nil)

  defp stage_explanation(assigns) do
    assigns = assign(assigns, :problem, outcome_problem?(assigns.occurrence))

    ~H"""
    <div :if={@problem} class="factory-stage-explanation" data-occurrence={@occurrence.id}>
      <p :if={@occurrence[:reason]}><strong>Reason</strong> {@occurrence.reason}</p>
      <p :if={!@occurrence[:reason]}>No reason was recorded for this occurrence.</p>
      <p :if={@occurrence[:next_action]}><strong>Next action</strong> {@occurrence.next_action}</p>
      <.link :if={@evidence_path} patch={@evidence_path}>Open saved work <.icon name="arrow" size={13} /></.link>
    </div>
    """
  end

  defp outcome_problem?(%{outcome: outcome}), do: outcome in @problem_outcomes
  defp outcome_problem?(_), do: false

  defp verification_view(%{current_occurrence_id: id, verification: %{occurrence_id: id, status: status} = check}, true)
       when is_binary(id) do
    if label = @verification_statuses[status], do: Map.put(check, :status_label, label)
  end

  defp verification_view(_report, _live?), do: nil

  defp stage_verification(%{agent: nil, stage: %{occurrence: %{id: id}}, verification: %{occurrence_id: id} = check}), do: check
  defp stage_verification(_model), do: nil

  attr(:check, :map, default: nil)
  attr(:announce, :boolean, default: false)

  defp verification_progress(assigns) do
    ~H"""
    <section :if={@check} class="factory-verification-progress" data-status={@check.status} data-occurrence={@check.occurrence_id}>
      <h3 role={if @announce, do: "status"}>Automatic verification · {@check.status_label}</h3>
      <div class="factory-stage-explanation">
        <p :if={@check[:step]}><strong>Step</strong> {@check.step}</p>
        <p :if={@check[:reason]}><strong>Reason</strong> {@check.reason}</p>
        <p :if={@check[:next_action]}><strong>Next action</strong> {@check.next_action}</p>
      </div>
    </section>
    """
  end

  attr(:model, :map, required: true)
  attr(:run, :map, default: nil)
  attr(:runs, :list, required: true)
  attr(:run_key, :string, default: nil)
  attr(:fresh, :atom, required: true)
  attr(:request, :map, default: nil)
  attr(:recent, :list, required: true)
  attr(:inspection, :boolean, default: false)
  attr(:trace, :string, default: "summary")
  attr(:base, :string, required: true)
  attr(:payload, :map, default: nil)
  attr(:elapsed, :string, default: nil)
  attr(:saved_stage, :string, default: nil)
  attr(:blocked, :map, default: nil)
  attr(:holds, :integer, default: 0)
  attr(:evidence_path, :string, default: nil)

  @spec workflow(map()) :: Phoenix.LiveView.Rendered.t()
  def workflow(assigns) do
    ~H"""
    <div class="view">
      <section class="metric-strip" aria-label="Runtime metrics">
        <.metric label="Running" value={get_in(@payload, [:counts, :running])} icon="activity" note="Active issue sessions" />
        <.metric label="Blocked workers" value={get_in(@payload, [:counts, :blocked])} icon="handoff" note="Codex input or approval" />
        <.metric label="Retrying" value={get_in(@payload, [:counts, :retrying])} icon="clock" note="Retry queue" />
        <.metric label="Total tokens" value={get_in(@payload, [:codex_totals, :total_tokens])} icon="token" note="Recorded by the runtime" />
      </section>
      <section class="session-panel" aria-labelledby="session-title">
        <div class="panel session-work">
          <header class="panel-head session-head">
            <div class="session-heading">
              <span class="section-symbol"><.icon name="branch" /></span>
              <div>
                <h2 id="session-title">Session workflow</h2>
                <div class="issue-line">
                  <.link :if={@run} patch={path(@base, "board", %{issue: @run.issue_identifier})} class="issue-tag">{@run.issue_identifier}</.link>
                  <span>{session_status(@run, @payload, @fresh)}</span>
                  <span :if={@elapsed} class="meta mono">{@elapsed}</span>
                </div>
              </div>
            </div>
            <form :if={@runs != [] || @run} id="factory-run-form" phx-change="select_run" class="issue-select">
              <label class="sr-only" for="factory-run">Selected session</label>
              <select name="run" id="factory-run" aria-label="Selected session">
                <option :if={@run && !Enum.any?(@runs, &(&1.key == @run_key))} value={@run_key} selected>{@run.issue_identifier} · Saved session</option>
                <option :for={run <- @runs} value={run.key} selected={run.key == @run_key}>{run.issue_identifier} · {run.label}</option>
              </select>
            </form>
            <span class="map-mode"><.icon name="lock" size={13} />Read-only map</span>
          </header>
          <.request_strip :if={@request} request={@request} />
          <.request_strip :for={wait <- @model.waits} request={wait} />
          <div :if={@blocked && !@request} class="request-strip" data-kind="owner">
            <span class="request-mark"><.icon name="lock" size={18} /></span>
            <div class="request-copy"><strong>Runtime waiting for input or approval</strong><p>Review the bound Codex session for the available response.</p></div>
          </div>
          <.verification_progress check={@model.verification} announce={true} />
          <.stage_summary result={@model.result} evidence_path={@evidence_path} />
          <p id="factory-stage-result" class="sr-only" role="status" phx-hook="FactoryStageNotice"
            data-observation={@model.result && @model.result.id} data-message={@model.result && @model.result.text}></p>
          <div class="map-column">
            <.stage_grid stages={@model.stages} selected={@model.stage && @model.stage.id} empty={map_empty(@run, @fresh, @payload)} />
            <div class="transport">
              <div class="progress-detail">
                <div class="progress-ticks" aria-hidden="true"><i :for={stage <- @model.stages} class={stage.state}></i></div>
                <span :if={@model.current_stage}>{@model.current_stage.label} · {@model.current_stage.result}</span>
                <span :if={!@model.current_stage && @saved_stage}>Saved checkpoint · {@saved_stage}</span>
                <span :if={!@model.current_stage && !@saved_stage && @run}>Waiting for a verified stage report</span>
              </div>
              <span :if={@model.report[:version]} class="meta">Workflow v{@model.report.version}</span>
            </div>
          </div>
        </div>
        <aside class="panel session-agents" aria-labelledby="factory-roster-title">
          <div class="panel-head"><h2 id="factory-roster-title">Session agents</h2><span class="roster-count">{length(@model.agents)}</span></div>
          <p :if={@model.agents == []} class="panel-empty">No session agents reported.</p>
          <div :if={@model.agents != []} class="agent-rows">
            <.agent_row :for={agent <- @model.agents} agent={agent} selected={@model.agent && @model.agent.id} />
          </div>
        </aside>
        <.inspector model={@model} recent={@recent} trace={@trace} inspection={@inspection} evidence_path={@evidence_path} />
      </section>

      <div class="lower-grid">
        <.diagnostics payload={@payload} fresh={@fresh} holds={@holds} elapsed={@elapsed} />
        <section class="panel activity-card">
          <div class="panel-head">
            <div><h2>Session activity</h2><p :if={@run}>{@run.issue_identifier} · Retained public events</p></div>
            <.link class="panel-link" patch={path(@base, "events", %{issue: @run && @run.issue_identifier, run: @run && @run[:attempt_id]})} aria-label="Open event log"><.icon name="arrow" size={16} /></.link>
          </div>
          <div class="recent-events">
            <p :if={@recent == []} class="empty">No retained activity for this session.</p>
            <.recent_row :for={event <- @recent} event={event} />
          </div>
        </section>
      </div>
    </div>
    """
  end

  defp session_status(%{live: true}, _payload, _fresh), do: "Active session"
  defp session_status(%{status: "waiting"}, _payload, _fresh), do: "Waiting for input"
  defp session_status(%{status: status}, _payload, _fresh), do: "Saved session · " <> String.capitalize(status)
  defp session_status(_, %{counts: %{running: 0}}, :live), do: "Idle"
  defp session_status(_, _, :loading), do: "Loading"
  defp session_status(_, _, _), do: "No selected run"

  defp map_empty(_run, :loading, _payload), do: "Loading runtime snapshot…"
  defp map_empty(_run, :unavailable, _payload), do: "Runtime snapshot unavailable"
  defp map_empty(nil, _fresh, _payload), do: "No active sessions"
  defp map_empty(_run, _fresh, _payload), do: "Workflow stages unreported"

  attr(:model, :map, required: true)
  attr(:id, :string, default: "factory-inspector")
  attr(:recent, :list, required: true)
  attr(:inspection, :boolean, default: false)
  attr(:trace, :string, default: "summary")
  attr(:evidence_path, :string, default: nil)
  attr(:empty_label, :string, default: "Select a reported stage or specialist to inspect the session.")

  @spec inspector(map()) :: Phoenix.LiveView.Rendered.t()
  def inspector(assigns) do
    ~H"""
    <aside id={@id} class="inspector inline-inspector" aria-label="Session inspector" tabindex="-1"
      phx-hook="FactoryStageInspector" data-stage={if !@model.agent && @model.stage, do: @model.stage.id}>
      <div class="inspector-head">
        <h3>Session inspector</h3>
        <button :if={@inspection} type="button" class="text-action" phx-click="follow">Follow session</button>
      </div>
      <div :if={@model.agent || @model.stage} class="inspector-id">
        <.avatar :if={@model.agent} role={@model.agent.role} size={54} />
        <div>
          <h3>{if @model.agent, do: @model.agent.label, else: @model.stage.label}</h3>
          <.status :if={@model.agent} state={@model.agent.state} label={@model.agent.status_label} />
          <.status :if={!@model.agent && @model.stage} state={@model.stage.state} label={@model.stage.result} />
        </div>
      </div>
      <div :if={@model.agent || @model.stage} class="trace-tabs" role="group" aria-label="Inspector view">
        <button :for={{id, label} <- [{"summary", "Summary"}, {"activity", "Activity log"}, {"plan", "Plan & decisions"}]} type="button"
          phx-click="trace" phx-value-tab={id} aria-pressed={to_string(@trace == id)}>{label}</button>
      </div>
      <div :if={@model.agent || @model.stage} class="trace-body">
        <.verification_progress check={stage_verification(@model)} />
        <.stage_explanation :if={@model.stage && !@model.agent} occurrence={@model.stage.occurrence} evidence_path={@evidence_path} />
        <%= case @trace do %>
          <% "activity" -> %>
            <p class="meta">Retained activity for the selected run</p>
            <ol :if={@recent != []} class="trace-log">
              <li :for={event <- @recent}><strong>{event.title}</strong><time datetime={event.at}>{event.at}</time></li>
            </ol>
            <p :if={@recent == []}>No retained activity.</p>
          <% "plan" -> %>
            <p class="meta">Saved checkpoints and decision events in the retained run</p>
            <ol :if={Enum.any?(@recent, &(&1.kind == "checkpoint"))}>
              <li :for={event <- Enum.filter(@recent, &(&1.kind == "checkpoint"))}>{event.title}<p>{event.text}</p></li>
            </ol>
            <p :if={!Enum.any?(@recent, &(&1.kind == "checkpoint"))}>No saved checkpoint or decision events.</p>
          <% _ -> %>
            <p :if={@model.agent && @model.agent.description}>{@model.agent.description}</p>
            <dl :if={@model.agent}>
              <dt :if={!@model.agent[:defined]}>Instance</dt><dd :if={!@model.agent[:defined]} class="mono">{@model.agent.instance || String.slice(@model.agent.id, -8, 8)}</dd>
              <dt :if={!@model.agent.role}>Role</dt><dd :if={!@model.agent.role}>Unreported</dd>
              <dt :if={@model.agent.output}>Expected output</dt><dd :if={@model.agent.output}>{@model.agent.output}</dd>
            </dl>
            <dl :if={@model.stage}>
              <dt>Stage</dt><dd>{@model.stage.label} · {@model.stage.result}</dd>
              <dt :if={@model.stage.occurrence}>Occurrence</dt><dd :if={@model.stage.occurrence} class="mono">{@model.stage.occurrence.id}</dd>
              <dt :if={@model.stage.occurrence}>Observed</dt>
              <dd :if={@model.stage.occurrence}><time datetime={@model.stage.occurrence.finished_at || @model.stage.occurrence.entered_at}>
                {@model.stage.occurrence.finished_at || @model.stage.occurrence.entered_at}
              </time></dd>
            </dl>
            <details :if={@model.stage && length(@model.stage.history) > 1} id={"stage-history-#{@model.stage.id}"} phx-mounted={JS.ignore_attributes("open")}>
              <summary>Prior occurrences</summary>
              <ol>
                <li :for={entry <- tl(@model.stage.history)}>
                  <time datetime={entry.finished_at || entry.entered_at}>{entry.finished_at || entry.entered_at}</time>
                  · {if entry.outcome, do: String.capitalize(entry.outcome), else: "Outcome unreported"} · <code class="mono">{entry.id}</code>
                  <.stage_explanation occurrence={entry} evidence_path={@evidence_path} />
                </li>
              </ol>
            </details>
        <% end %>
      </div>
      <p :if={!@model.agent && !@model.stage} class="inspector-empty">{@empty_label}</p>
    </aside>
    """
  end

  attr(:event, :map, required: true)

  @spec recent_row(map()) :: Phoenix.LiveView.Rendered.t()
  def recent_row(assigns) do
    ~H"""
    <div class="event-row">
      <span class="section-symbol"><.icon name={if @event.kind == "checkpoint", do: "flag", else: "log"} size={15} /></span>
      <div class="event-text"><strong>{@event.title}</strong><small>{String.capitalize(@event.kind)}</small></div>
      <time class="event-time" datetime={@event.at} title={@event.at}>{short_time(@event.at)}</time>
    </div>
    """
  end

  attr(:payload, :map, default: nil)
  attr(:fresh, :atom, required: true)
  attr(:holds, :integer, default: 0)
  attr(:elapsed, :string, default: nil)

  @spec diagnostics(map()) :: Phoenix.LiveView.Rendered.t()
  def diagnostics(assigns) do
    ~H"""
    <section class="panel diagnostic-panel">
      <div class="panel-head">
        <div><h2>Runtime diagnostics</h2><p>Local runtime and issue queue</p></div>
        <span class={["diag-badge", @fresh != :live && "has-error"]}><i></i>{diagnostic_status(@fresh)}</span>
      </div>
      <dl class="diagnostic-rows">
        <dt>Retries</dt><dd>{get_in(@payload, [:counts, :retrying]) || "—"}</dd>
        <dt>Held issues</dt><dd>{if @payload, do: @holds, else: "—"}</dd>
        <dt>Selected runtime</dt><dd>{@elapsed || "—"}</dd>
        <dt>Completed Codex runtime</dt><dd>{runtime_label(get_in(@payload, [:codex_totals, :seconds_running]))}</dd>
        <dt>Backlog review</dt><dd>{get_in(@payload, [:queue_review, :message]) || "Unavailable"}</dd>
        <dt>Rate limits</dt>
        <dd>
          <details :if={@payload && @payload.rate_limits} id="runtime-rate-limits" phx-mounted={JS.ignore_attributes("open")}><summary>View latest rate limits</summary><pre class="issue-output">{inspect(@payload.rate_limits, pretty: true, limit: 40)}</pre></details>
          <span :if={!@payload || !@payload.rate_limits}>Unavailable</span>
        </dd>
      </dl>
      <details :if={@payload && @payload.retrying != []} class="runtime-retry-list" id="runtime-retry-list" phx-mounted={JS.ignore_attributes("open")}>
        <summary>Retry queue</summary>
        <ul><li :for={entry <- @payload.retrying}><code class="mono">{entry.issue_identifier}</code> · Attempt {entry.attempt} · {entry.due_at || "Due time unavailable"} <span :if={entry.error}>{entry.error}</span></li></ul>
      </details>
    </section>
    """
  end

  defp runtime_label(seconds) when is_number(seconds) do
    whole_seconds = trunc(seconds)
    "#{div(whole_seconds, 60)}m #{rem(whole_seconds, 60)}s"
  end

  defp runtime_label(_), do: "Unavailable"

  defp diagnostic_status(:live), do: "Live"
  defp diagnostic_status(:stale), do: "Stale"
  defp diagnostic_status(:loading), do: "Loading"
  defp diagnostic_status(_), do: "Unavailable"

  attr(:model, :map, required: true)
  attr(:search, :string, default: "")
  attr(:recent, :list, required: true)
  attr(:trace, :string, required: true)
  attr(:inspection, :boolean, required: true)

  @spec directory(map()) :: Phoenix.LiveView.Rendered.t()
  def directory(assigns) do
    needle = String.downcase(String.trim(assigns.search))
    agents = Enum.filter(assigns.model.agents, &String.contains?(String.downcase("#{&1.label} #{&1.role} #{&1.instance}"), needle))

    definitions =
      Enum.filter(assigns.model.definitions, &String.contains?(String.downcase("#{&1.label} #{&1.group}"), needle))

    assigns = assign(assigns, agents: agents, definitions: definitions)

    ~H"""
    <section class="view factory-directory" id="factory-agent-directory" phx-hook="FactoryDirectory"
      data-selected-agent={@model.agent && @model.agent.id} aria-label="Agent directory">
      <div class="directory-tools">
        <span class="meta">Session agents {length(@agents)} · Declared roles {length(@definitions)}</span>
        <form id="factory-agent-search" phx-change="agent_search">
          <label class="search"><.icon name="search" size={16} /><span class="sr-only">Search agents</span>
            <input name="search" type="search" placeholder="Search agents" value={@search} maxlength="120" phx-debounce="200" />
          </label>
        </form>
      </div>
      <p :if={@agents == [] && @definitions == []} class="panel panel-empty">{if @search == "", do: "No session agents or workflow roles reported.", else: "No matching agents or roles."}</p>
      <div :if={@agents != []} class="directory-grid" aria-label="Session agents">
        <.agent_card :for={agent <- @agents} agent={agent} selected={@model.agent && @model.agent.id} />
      </div>
      <section :if={@definitions != []} class="view">
        <h2>Workflow roles</h2>
        <div class="directory-grid">
          <.agent_card :for={role <- @definitions} agent={role} selected={@model.agent && @model.agent.id} />
        </div>
      </section>
      <.inspector :if={@model.agent} model={@model} recent={@recent} trace={@trace} inspection={@inspection} />
    </section>
    """
  end

  attr(:agent, :map, required: true)
  attr(:selected, :string, default: nil)

  defp agent_card(assigns) do
    ~H"""
    <button type="button" class={["panel agent-card", @agent[:defined] && "agent-card-defined"]} phx-click="inspect_agent" phx-value-id={@agent.id} data-agent-id={@agent.id}
      aria-pressed={to_string(@selected == @agent.id)}>
      <span class="agent-id"><.avatar role={@agent.role} /><span><strong>{@agent.label}</strong><small>{@agent.group || @agent.instance}</small></span></span>
      <p :if={@agent.description}>{@agent.description}</p>
      <p :if={@agent[:defined] && @agent.output} class="meta"><strong>Output</strong> {@agent.output}</p>
      <span class="card-foot"><.status state={@agent.state} label={@agent.status_label} /><code :if={@agent.instance} class="mono">{@agent.instance}</code></span>
    </button>
    """
  end

  attr(:model, :map, required: true)

  @spec definition(map()) :: Phoenix.LiveView.Rendered.t()
  def definition(assigns) do
    ~H"""
    <.dialog id="factory-definition" title="Workflow definition" close="close_definition">
      <p>The frozen definition for this run · Version {@model.report[:version]}</p>
      <ol class="definition-list"><li :for={stage <- @model.stages}>{stage.label}</li></ol>
      <details id="factory-definition-json" class="definition-source" phx-mounted={JS.ignore_attributes("open")}>
        <summary>View definition as JSON</summary>
        <pre>{Jason.encode!(Map.take(@model.report, [:version, :stages, :roles]), pretty: true)}</pre>
      </details>
    </.dialog>
    """
  end

  defp short_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _} -> Calendar.strftime(time, "%H:%M")
      _ -> value
    end
  end

  defp short_time(_), do: nil
end
