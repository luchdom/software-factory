window.FactorySession = (() => {
  "use strict";
  const { agents, stages } = FactoryWorkflow;
  const { el, icon, avatar, badge, station, action, option, pair, elementFrom } = FactoryUI;
  const { asciiTime, agentStatus, reviewRequest } = FactoryPatterns;
  const data = FactoryData;
  const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");

  function create({ onPin, onStep, onToggle, onRun, onAnswer }) {
    const element = elementFrom(`
      <section class="session-panel" aria-labelledby="session-title">
        <div class="panel session-work">
        <header class="panel-head session-head">
          <div class="session-heading"><span class="section-symbol"><i data-icon="branch"></i></span>
            <div><h2 id="session-title">Session workflow</h2><div id="issue-line" class="issue-line"></div></div>
          </div>
          <label class="issue-select" id="run-field" hidden><span class="sr-only">Selected session</span><select id="run-picker"></select></label>
          <span id="map-mode" class="map-mode"><i data-icon="lock" data-size="13"></i>Read-only map</span>
        </header>
          <div id="request-strip" class="request-strip" hidden></div>
          <span id="decision-announcement" class="sr-only" role="status"></span>
          <div class="map-column">
            <div class="graph-surface"><ol class="graph-grid" id="graph" aria-label="Workflow stages in handoff order"></ol></div>
            <div class="transport">
              <div class="progress-detail"><div id="progress-ticks" class="progress-ticks" aria-hidden="true"></div><span id="stage-progress"></span></div>
              <div id="replay-controls" class="replay-controls">
                <button id="previous" type="button" class="icon-button" aria-label="Previous replay event" title="Previous event"><i data-icon="prev" data-size="14"></i></button>
                <button id="play-pause" type="button" class="play-pause"><i data-icon="pause" data-size="14"></i><span>Pause replay</span></button>
                <button id="next" type="button" class="icon-button" aria-label="Next replay event" title="Next event"><i data-icon="next" data-size="14"></i></button>
              </div>
              <span id="live-sync" class="meta" hidden></span>
            </div>
          </div>
        </div>
        <aside class="panel session-agents" aria-labelledby="roster-title">
          <div class="panel-head"><h2 id="roster-title">Session agents</h2><span class="roster-count"></span></div>
          <div id="roster-active" class="agent-rows"></div>
          <details id="roster-more"><summary><span></span><i data-icon="down" data-size="14"></i></summary><div id="roster-others" class="agent-rows"></div></details>
        </aside>
        <aside id="inspector" class="inspector inline-inspector" aria-label="Agent inspector"></aside>
      </section>
    `);
    const $ = id => element.querySelector("#" + id);
    const put = (id, ...children) => $(id).replaceChildren(...children);
    const text = (id, value) => { $(id).textContent = value; };
    let model, traceView = "summary", inspectedAgent = null;
    $("roster-more").open = !matchMedia("(max-width: 750px)").matches;
    element.querySelector(".roster-count").textContent = Object.keys(agents).length;

    function scrollToInspector(event) {
      if (event.detail && matchMedia("(max-width: 650px)").matches) {
        $("inspector").scrollIntoView({ block: "nearest", behavior: reducedMotion.matches ? "instant" : "smooth" });
      }
    }

    function inspectAgent(id) {
      const report = model.run?.report;
      const { incoming, outgoing } = agentStatus(id, model);
      const stage = (report?.agent === id || incoming || outgoing) ? report.stage :
        stages.find(s => s.id === model.pinned && s.team.includes(id))?.id ||
        model.events.find(e => e.run === model.run?.key && e.agent === id && e.stage)?.stage ||
        stages.find(s => s.team.includes(id)).id;
      inspectedAgent = id;
      onPin(stage);
    }

    function drawRoster() {
      const { run, pinned } = model;
      const chosen = stages.find(s => s.id === pinned);
      const selected = inspectedAgent || (chosen && chosen.id !== run?.report?.stage ? chosen.team[0] : run?.report?.agent);
      const involved = new Set();
      if (run?.report?.agent) involved.add(run.report.agent);
      for (const r of run?.requests || []) {
        involved.add(r.from); if (r.to !== "operator") involved.add(r.to);
      }
      const others = Object.keys(agents).filter(id => !involved.has(id));
      function row(id) {
        const state = agentStatus(id, model);
        const button = el("button", "roster-agent"); button.type = "button"; button.dataset.rosterAgent = id;
        button.setAttribute("aria-pressed", String(selected === id));
        button.append(avatar(id, 32), el("strong", "", agents[id].name), badge(state.state, state.label));
        button.onclick = event => { inspectAgent(id); scrollToInspector(event); };
        return button;
      }
      put("roster-active", ...[...involved].map(row)); put("roster-others", ...others.map(row));
      $("roster-more").hidden = !others.length;
      $("roster-more").querySelector("summary span").textContent = involved.size ? "Other agents (" + others.length + ")" : "All agents (" + others.length + ")";
    }

    function currentRequest() {
      const run = model.run;
      if (run?.kind === "stopped") return null;
      if (run?.requests?.length) return run.requests.at(-1);
      return run?.receipt && run.report?.stage === run.receipt.request.stage ? run.receipt.request : null;
    }

    function openRequest(trigger) {
      const request = currentRequest();
      if (!request) return;
      const submit = model.source === "demo" ? (runKey, requestId, value) => {
        if (model.source !== "demo" || model.run?.key !== runKey || currentRequest()?.id !== requestId) return false;
        return onAnswer(runKey, requestId, value);
      } : null;
      reviewRequest(model.run, request, trigger, submit);
    }

    function drawRequest() {
      const bar = $("request-strip"), request = currentRequest();
      bar.hidden = !request;
      if (!request) { bar.replaceChildren(); delete bar.dataset.notice; text("decision-announcement", ""); return; }
      const saved = model.run.receipt?.request.id === request.id ? model.run.receipt.answer : null;
      const owner = request.to === "operator";
      bar.dataset.kind = saved ? "resolved" : owner ? "owner" : "agent";
      const mark = el("span", "request-mark"), copy = el("div", "request-copy");
      mark.append(icon(saved ? "checkCircle" : owner ? "person" : "handoff", 19));
      const title = saved ? "Your answer was recorded" : owner ? agents[request.from].name + (request.inputLabel ? " needs your answer" : " needs your decision") : agents[request.from].name + " is waiting on " + agents[request.to].name;
      const detail = saved ? saved.label + ". " + agents[model.run.report.agent].name + " has resumed work." : request.question;
      copy.append(el("strong", "", title), el("p", "", detail));
      const notice = model.run.key + "/" + request.id + "/" + (saved?.id || "open");
      if (bar.dataset.notice !== notice) {
        bar.dataset.notice = notice;
        text("decision-announcement", title + ". " + (saved ? saved.label : request.question));
      }
      const button = action(saved ? "View answer" : request.inputLabel ? "Answer question" : owner ? "Review decision" : "View request", "right", "request-action");
      button.id = "review-request"; button.setAttribute("aria-haspopup", "dialog");
      button.onclick = () => openRequest(button);
      bar.replaceChildren(mark, copy, button);
    }

    function stateOf(stage, run) {
      const { source, snapshot } = model;
      if (!run) return source === "live" && !snapshot ? "unknown" : "idle";
      const r = run.report;
      if (!r) return "unknown";
      if (r.stage === stage.id) return r.status;
      if (r.completed.includes(stage.id)) return "complete";
      return source === "demo" ? "idle" : "unknown";
    }

    function drawMap(run) {
      const { source, pinned, playing, failure } = model;
      const r = run?.report, selected = pinned || r?.stage;
      const nodes = [], ticks = [];
      for (const [i, stage] of stages.entries()) {
        const row = Math.floor(i / 3), reverse = row % 2 === 1;
        const item = el("li", "graph-node"), state = stateOf(stage, run);
        item.style.setProperty("--row", row + 1);
        item.style.setProperty("--col", reverse ? 3 - i % 3 : i % 3 + 1);
        if (i < stages.length - 1) {
          const following = stages[i + 1];
          const direction = i % 3 === 2 ? "south" : reverse ? "west" : "east";
          const color = state === "complete" && following.id === r?.stage && stage.team.includes(r.from) && ["working", "waiting"].includes(r.status) ?
            "current " + (r.status === "waiting" ? "waiting" : "") : state === "complete" && stateOf(following, run) === "complete" ? "traversed" : "";
          const wire = el("span", "wire " + direction + " " + color);
          wire.setAttribute("aria-hidden", "true"); item.append(wire);
        }
        const future = source === "demo" && run && stage.id !== r?.stage;
        const node = station(stage, state, selected === stage.id, future ? "Upcoming" : "Idle");
        node.onclick = event => {
          inspectedAgent = null;
          onPin(stage.id);
          scrollToInspector(event);
        };
        item.append(node); nodes.push(item); ticks.push(el("i", state));
      }
      put("graph", ...nodes); put("progress-ticks", ...ticks);
      $("graph").classList.toggle("quiet", source === "demo" ? !playing || r?.status === "waiting" : Boolean(failure) || r?.status === "waiting");
      const index = stages.findIndex(s => s.id === r?.stage);
      text("stage-progress", run?.kind === "stopped" ? "Run stopped · Issue on hold" :
        index >= 0 ? "Stage " + (index + 1) + " of " + stages.length : stages.length + " workflow stages");
    }

    function drawInspector(run) {
      const { source, pinned, snapshot } = model;
      const report = run?.report;
      const stage = stages.find(s => s.id === (pinned || report?.stage));
      const head = el("div", "inspector-head");
      head.append(el("h3", "", "Agent inspector"));
      if (pinned) {
        const follow = action("Follow session", "inspect", "text-action");
        follow.id = "follow-session"; follow.onclick = () => { inspectedAgent = null; onPin(null); };
        head.append(follow);
      } else head.append(icon("inspect", 15));
      if (!stage) {
        const empty = el("div", "inspector-empty");
        empty.append(icon("signal", 24), el("h3", "", run ? "Ownership unreported" : !snapshot ? "Waiting for runtime" : "No active session"),
          el("p", "", run ? "Select a step or agent to inspect its role. The runtime has not reported a specialist for this session."
            : "Select any step or agent to read its definition."));
        if (run?.activity) {
          const list = el("dl"); pair(list, "Latest runtime activity", run.activity, "activity-note"); empty.append(list);
        }
        put("inspector", head, empty); return;
      }
      const current = stage.id === report?.stage;
      const agentId = inspectedAgent || (current ? report.agent : stage.team[0]), agent = agents[agentId];
      const participant = agentStatus(agentId, model);
      const currentLead = current && agentId === report.agent;
      const identity = el("div", "inspector-id"), title = el("div", "status-pill");
      title.append(el("h3", "", agent.name), badge(participant.state, participant.label));
      identity.append(avatar(agentId, 61), title);
      const list = el("dl");
      pair(list, "Stage", stage.name);
      if (participant.outgoing || participant.incoming) pair(list, participant.outgoing ? "Open question" : "Preparing a reply", (participant.outgoing || participant.incoming).question, "activity-note");
      else if (currentLead && report.activity) pair(list, run.kind === "stopped" ? "Last activity" : "Current activity", report.activity, "activity-note");
      else pair(list, "Produces", agent.output);
      if (currentLead && source === "live") pair(list, "Role reported at", asciiTime(report.at));
      if (currentLead && report.from) pair(list, "Handed off by", agents[report.from].name);
      const next = stages[stages.indexOf(stage) + 1];
      if (next) pair(list, "Next in workflow", next.name);
      if (!next) pair(list, "Completion", "Verified merge and issue outcome");
      if (stage.team.length > 1) pair(list, "Stage roles", stage.team.map(id => agents[id].name).join(", "));
      const tabs = el("div", "trace-tabs");
      tabs.setAttribute("role", "group"); tabs.setAttribute("aria-label", "Agent details");
      for (const [key, label] of [["summary","Summary"], ["log","Activity log"], ["plan","Plan"]]) {
        const tab = el("button", "", label); tab.type = "button"; tab.dataset.trace = key;
        tab.setAttribute("aria-pressed", String(traceView === key));
        tab.onclick = () => {
          traceView = key; drawInspector(run);
          $("inspector").querySelector('[data-trace="' + key + '"]').focus({ preventScroll: true });
        };
        tabs.append(tab);
      }
      const body = traceView === "summary" ? el("div", "trace-body") : FactoryWorkspace.trace(traceView, agentId, stage, model);
      if (traceView === "summary") body.append(el("p", "", agent.definition), list);
      put("inspector", head, identity, tabs, body);
    }

    function update(next) {
      if (!next.pinned || model?.run?.key !== next.run?.key || model?.source !== next.source) inspectedAgent = null;
      model = next;
      const { run, source, snapshot, selectedRun, frame, playing, failure } = model;
      const focus = document.activeElement;
      const stageFocus = element.contains(focus) ? focus.dataset.stage : null;
      const info = [];
      if (run) info.push(el("span", "issue-tag", run.issue), el("span", "", run.title));
      else info.push(el("span", "", snapshot ? "No running, blocked or retrying issues" : "Waiting for a runtime snapshot"));
      put("issue-line", ...info);
      const runs = snapshot?.runs || [];
      $("run-field").hidden = source !== "live" || runs.length < 2;
      $("map-mode").hidden = !$("run-field").hidden;
      if (!$("run-field").hidden) {
        const picker = $("run-picker");
        const signature = JSON.stringify(runs.map(r => [r.key,r.kind]));
        if (signature !== picker.dataset.signature) {
          picker.replaceChildren(...runs.map(r => option(r.key, r.issue + " · " + r.kind))); picker.dataset.signature = signature;
        }
        picker.value = selectedRun;
      }
      drawMap(run); drawRoster(); drawInspector(run); drawRequest();
      $("replay-controls").hidden = source !== "demo"; $("live-sync").hidden = source !== "live";
      if (source === "demo") {
        const held = run?.requests?.some(r => r.to === "operator");
        const stopped = run?.kind === "stopped", end = stopped || frame === data.frames.length - 1;
        const name = held ? "Awaiting your answer" : end ? "Restart replay" : playing ? "Pause replay" : "Play replay";
        const b = $("play-pause");
        if (b.textContent.trim() !== name) b.replaceChildren(icon(held ? "clock" : end ? "replay" : playing ? "pause" : "play", 14), el("span", "", name));
        b.disabled = Boolean(held);
        $("previous").disabled = stopped || frame === 0; $("next").disabled = end || Boolean(held);
        if (held && (focus === $("next") || focus === b)) $("review-request")?.focus({ preventScroll: true });
      } else text("live-sync", snapshot ? (failure ? "Last snapshot " : "Synced ") + asciiTime(snapshot.at) : "Awaiting snapshot");
      if (stageFocus) $("graph").querySelector('[data-stage="' + CSS.escape(stageFocus) + '"]')?.focus({ preventScroll: true });
      if (focus.id === "follow-session") {
        ($("follow-session") || $("graph").querySelector('[aria-pressed="true"]'))?.focus({ preventScroll: true });
      }
      if (focus.dataset.trace) $("inspector").querySelector('[data-trace="' + focus.dataset.trace + '"]')?.focus({ preventScroll: true });
      if (focus.dataset.rosterAgent) element.querySelector('[data-roster-agent="' + CSS.escape(focus.dataset.rosterAgent) + '"]')?.focus({ preventScroll: true });
      if (focus.id === "review-request") $("review-request")?.focus({ preventScroll: true });
    }

    $("previous").onclick = () => onStep(-1);
    $("next").onclick = () => onStep(1);
    $("play-pause").onclick = onToggle;
    $("run-picker").onchange = event => onRun(event.target.value);
    return { element, update, inspectAgent, openRequest };
  }

  function replay(onChange, autoplay = false, example = "replay") {
    const interval = 14000;
    let frame = Object.hasOwn(data.examples, example) ? data.examples[example] : data.examples.replay;
    let playing = autoplay && !reducedMotion.matches && frame === data.examples.replay;
    let response = null, stopEvent = null, written = example === "written-answer";
    let played = 0, since = performance.now();
    const elapsed = () => played + (playing ? performance.now() - since : 0);
    const pending = () => !response && frame === data.examples["your-input"];
    function go(index, play) {
      const limit = response ? data.frames.length - 1 : data.examples["your-input"];
      frame = Math.max(0, Math.min(index, limit));
      playing = play && !pending() && frame < data.frames.length - 1;
      played = 0;
      since = performance.now();
      onChange();
    }
    function pause() { played = elapsed(); playing = false; }
    function toggle() {
      if (stopEvent) { stopEvent = null; response = null; return go(0, true); }
      if (pending()) return;
      if (frame === data.frames.length - 1) { response = null; return go(0, true); }
      played = elapsed();
      since = performance.now();
      playing = !playing;
      onChange();
    }
    function stop(key) {
      const run = data.exampleRun(frame, response, written);
      if (stopEvent || run.key !== key || run.kind !== "running") return false;
      const at = Math.max(run.at, run.started + data.frames[frame].seconds * 1000 + Math.floor(elapsed())) + 1;
      pause();
      stopEvent = {
        key: "operator-stop", run: key, issue: run.issue, actor: "operator", stage: run.report.stage,
        kind: "Session", status: "stopped", at, title: "Operator stopped the run",
        message: "The issue is on hold. The checkpoint and workspace are saved."
      };
      onChange();
      return true;
    }
    function answer(runKey, requestId, value) {
      if (stopEvent || !pending()) return false;
      const run = data.exampleRun(frame, null, written);
      const request = run.requests.find(item => item.to === "operator" && item.id === requestId);
      if (run.key !== runKey || !request) return false;
      const accepted = data.answerFor(request, value);
      if (!accepted) return false;
      response = request.options ? accepted.id : { text: accepted.label };
      go(frame, false); return true;
    }
    reducedMotion.addEventListener("change", event => {
      if (event.matches && playing) { pause(); onChange(); }
    });
    return {
      get frame() { return frame; }, get playing() { return playing; },
      get run() {
        const run = data.exampleRun(frame, response, written);
        if (!stopEvent) return run;
        return { ...run, kind: "stopped", at: stopEvent.at, activity: stopEvent.message, requests: [],
          report: { ...run.report, status: "stopped", at: stopEvent.at, activity: stopEvent.message } };
      },
      get events() {
        const events = data.exampleEvents(frame, response, written);
        return stopEvent ? [stopEvent, ...events] : events;
      },
      get seconds() { return data.frames[frame].seconds + Math.floor(elapsed() / 1000); },
      step(delta) { if (!stopEvent) go(frame + delta, false); }, toggle, pause, stop, answer,
      reset(scenario) { response = null; stopEvent = null; written = scenario === "written-answer"; go(data.examples[scenario] ?? data.examples.replay, false); },
      tick() { if (playing && elapsed() >= interval) go(frame + 1, true); }
    };
  }
  return { create, replay };
})();
