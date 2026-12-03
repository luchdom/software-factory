/* Dashboard specimens. Board and settings use local example data. */
window.FactoryWorkspace = (() => {
  "use strict";
  const { el, icon, avatar, action, pair, elementFrom, option } = FactoryUI;
  const { agents } = FactoryWorkflow;
  const { asciiTime } = FactoryPatterns;
  const { milestones, lanes, issues } = FactoryIssues;
  const laneNames = Object.fromEntries(lanes);

  function issueLane(issue, run) {
    return issue.id === run.issue && run.kind === "finished" ? "done" : issue.lane;
  }

  function runStatus(run) {
    if (run.kind === "stopped") return "Stopped";
    if (run.kind === "finished") return "Completed";
    if (run.kind === "blocked") return "Waiting for input";
    return run.report.status === "waiting" ? "Waiting for feedback" : "Running";
  }

  function issueDetails(issue, replay) {
    const run = replay.run;
    const result = { ...issue, state: laneNames[issueLane(issue, run)], dependencies: issue.dependencies.map(dependency =>
      dependency.id === run.issue && run.kind === "finished" ? { ...dependency, state: "Done" } : dependency) };
    if (issue.id !== run.issue) return result;

    const events = replay.events, latest = events[0], outcome = runStatus(run);
    result.held = run.kind === "stopped";
    result.run = {
      id: run.session, status: outcome, agentId: latest.agent, actor: latest.actor,
      event: latest.title, at: new Date(latest.at).toISOString()
    };
    if (run.receipt) {
      const answer = run.receipt.answer.label;
      result.checkpoint = {
        summary: "The fallback decision is recorded.",
        next: "Use the saved answer to verify routing for items without a warehouse.",
        detail: run.receipt.request.question + " " + answer
      };
      result.workpad = "Order 104 contains an item from North Warehouse, an item from South Warehouse and an unassigned item. The operator answered “" + answer + "”.";
    }
    if (run.kind === "finished" || result.held) {
      result.history = [{
        id: run.session, outcome, started: new Date(run.started).toISOString(), ended: result.run.at,
        summary: run.activity, events: events.slice().reverse().map(e => ({ at: new Date(e.at).toISOString(), text: e.title }))
      }, ...issue.history];
    }
    if (run.kind === "finished") {
      result.checkpoint = { summary: "Warehouse routing is verified and merged.", next: "No further action.", detail: run.activity };
    }
    return result;
  }

  function board({ replay, intake, canStop = () => true, onOpen }) {
    const element = elementFrom(`
      <div class="board-view"><div class="board-tools"><h2>Milestones</h2>
        <label class="option-field">Show<select aria-label="Filter issues by milestone"><option value="all">All milestones</option></select></label></div>
        <div class="milestone-grid"></div><div class="issue-board" aria-label="Issue board"></div></div>`);
    const filter = element.querySelector("select"), summaries = element.querySelector(".milestone-grid"), board = element.querySelector(".issue-board");
    const summaryButtons = [];
    let lastView;
    for (const m of milestones) {
      filter.append(option(m.id, m.name));
      const button = el("button", "panel milestone"); button.type = "button";
      const head = el("span", "milestone-top"); head.append(icon("flag", 16), el("strong", "", m.name), el("small", "", "Due " + m.target));
      const track = el("span", "milestone-bar"); track.append(el("i"));
      button.append(head, track, el("small", "milestone-progress"));
      button.onclick = () => { filter.value = filter.value === m.id ? "all" : m.id; update(); };
      summaries.append(button); summaryButtons.push(button);
    }
    function openIssue(id, trigger) {
      const issue = issues.find(item => item.id === id);
      if (!issue) return;
      const record = issueDetails(issue, replay);
      const run = replay.run;
      const stoppable = canStop() && issue.id === run.issue && run.kind === "running";
      const onStop = stoppable ? () => {
        if (!canStop() || !replay.stop(run.key)) return null;
        intake.pause();
        return issueDetails(issue, replay);
      } : null;
      const dialog = FactoryIssueDrawer.open(record, trigger || document.getElementById("board-" + id), { onStop });
      onOpen?.(id, dialog);
      if (stoppable && replay.playing) {
        replay.pause();
        dialog.addEventListener("close", () => {
          if (canStop() && replay.run.kind === "running" && !replay.playing && !matchMedia("(prefers-reduced-motion: reduce)").matches) replay.toggle();
        }, { once: true });
      }
      return dialog;
    }
    function card(issue, run) {
      const { id, title, milestone, agentId } = issue;
      const button = el("button", "board-card"); button.type = "button"; button.setAttribute("aria-haspopup", "dialog");
      button.id = "board-" + id;
      const top = el("span", "board-card-top"); top.append(el("span", "issue-tag", id), icon("arrowUp", 13));
      const foot = el("span", "board-card-foot"); foot.append(avatar(agentId, 28), el("span", "", agents[agentId].name));
      button.append(top, el("strong", "", title), el("small", "milestone-tag", milestone.name), foot);
      if (id === run.issue) {
        const status = run.kind === "stopped" ? "On hold" : runStatus(run);
        button.append(el("small", "board-run-tag", status));
      }
      button.onclick = () => openIssue(id, button);
      return button;
    }
    function update() {
      const run = replay.run, view = [filter.value, run.issue, run.kind, run.report.status].join("/");
      if (view === lastView) return;
      lastView = view;
      const focusedCard = board.contains(document.activeElement) ? document.activeElement.id : null;
      const filtered = issues.filter(i => filter.value === "all" || i.milestone.id === filter.value);
      summaryButtons.forEach((button, i) => {
        const id = milestones[i].id, group = issues.filter(issue => issue.milestone.id === id);
        const done = group.filter(issue => issueLane(issue, run) === "done").length;
        button.querySelector(".milestone-bar i").style.width = (group.length ? done / group.length * 100 : 0) + "%";
        button.querySelector(".milestone-progress").textContent = done + " of " + group.length + " issues complete";
        button.setAttribute("aria-pressed", String(filter.value === id));
      });
      board.replaceChildren(...lanes.map(([key, label]) => {
        const lane = el("section", "board-lane lane-" + key), title = el("h3", "lane-title");
        const items = filtered.filter(issue => issueLane(issue, run) === key);
        title.append(el("i"), el("span", "", label), el("small", "", String(items.length))); lane.append(title, ...items.map(issue => card(issue, run)));
        if (!items.length) lane.append(el("p", "lane-empty", "No issues"));
        return lane;
      }));
      if (focusedCard) document.getElementById(focusedCard)?.focus({ preventScroll: true });
    }
    filter.onchange = update; update();
    return { element, update, openIssue };
  }

  function telegramSettings() {
    const element = elementFrom(`
      <div class="settings-grid"><form class="panel settings-form" autocomplete="off">
        <header class="panel-head"><div class="ledger-title"><span class="section-symbol telegram-mark"><i data-icon="signal" data-size="18"></i></span>
          <div><h2>Telegram bot</h2><p>Notifications for the delivery workflow</p></div></div></header>
        <div class="settings-body">
          <label for="bot-token">Bot key</label><div class="secret-field"><input type="password" id="bot-token" spellcheck="false" autocomplete="off" placeholder="Enter an example bot key"><button type="button" class="reveal-key" aria-pressed="false">Show</button></div>
          <p class="field-note">Use a sample value for this preview. Credentials are never saved or sent.</p>
          <label for="chat-id">Chat ID</label><input id="chat-id" type="text" autocomplete="off" placeholder="Example chat ID">
          <fieldset class="notification-options"><legend>Send notifications for</legend>
            <label><input type="checkbox" checked>Feedback requests</label><label><input type="checkbox" checked>Blocked sessions</label><label><input type="checkbox">Completed runs</label>
          </fieldset>
        </div>
        <div class="settings-footer"><button class="button button-form button-primary" type="submit">Preview settings</button><button type="reset" class="button button-form">Reset</button><span class="meta" role="status"></span></div>
      </form><aside class="panel settings-preview"><h3>Notification preview</h3>
        <div class="message-preview"><div><span class="brand-mark small-mark" aria-hidden="true"><i></i><i></i><i></i></span><strong>Symphony</strong><small>Bot</small></div>
          <h4></h4><p></p><small>INV-248 · Warehouse routing</small></div>
      </aside></div>`);
    const form = element.querySelector("form"), token = element.querySelector("#bot-token"), chat = element.querySelector("#chat-id");
    const reveal = element.querySelector(".reveal-key"), status = element.querySelector("[role=status]");
    const checks = [...form.querySelectorAll('input[type="checkbox"]')];
    const messages = [["Feedback requested", "Auditor is waiting for the fallback warehouse decision."], ["Session blocked", "The delivery run is waiting for an operator response."],
      ["Run completed", "Coordinator verified the merge and recorded the outcome."]];
    function preview(preferred = -1) {
      const index = preferred >= 0 && checks[preferred].checked ? preferred : checks.findIndex(input => input.checked);
      const [title, body] = messages[index] || ["Notifications paused", "Select an event to preview its message."];
      element.querySelector(".message-preview h4").textContent = title; element.querySelector(".message-preview p").textContent = body;
    }
    function conceal() { token.type = "password"; reveal.textContent = "Show"; reveal.setAttribute("aria-pressed", "false"); }
    reveal.onclick = () => {
      if (token.type === "text") return conceal();
      token.type = "text"; reveal.textContent = "Hide"; reveal.setAttribute("aria-pressed", "true");
    };
    checks.forEach((input, i) => { input.onchange = () => { status.textContent = ""; preview(i); }; });
    form.onsubmit = event => {
      event.preventDefault(); token.value = ""; chat.value = ""; conceal();
      status.textContent = "Preview applied. Sample fields cleared.";
    };
    form.onreset = () => { queueMicrotask(() => { conceal(); status.textContent = ""; preview(); }); };
    preview(); return element;
  }

  function intake(onChange) {
    let open = true;
    const button = el("button", "intake-button"); button.type = "button";
    button.title = "Preview intake control";
    function paint() {
      button.dataset.state = open ? "open" : "paused";
      button.replaceChildren(icon(open ? "pause" : "play", 14), el("span", "", open ? "Pause intake" : "Resume intake"));
    }
    function setOpen(next) {
      if (next === open) return;
      open = next; paint(); onChange();
    }
    button.onclick = () => setOpen(!open);
    paint(); return { element: button, get open() { return open; }, pause() { setOpen(false); } };
  }

  function settings() {
    const shell = elementFrom(`
      <div class="settings-workspace"><div class="settings-rail"><h2>Workspace settings</h2>
        <div role="tablist" aria-label="Settings sections" aria-orientation="vertical"></div></div>
        <div class="settings-panels"></div></div>`);
    const general = elementFrom(`<section class="panel settings-sample"><h2>General</h2>
      <label>Workspace name<input type="text" value="Symphony Software Factory"></label>
      <label>Project<input type="text" value="Inventory"></label>
      <div class="settings-readout"><small>Workspace preview</small><strong></strong></div></section>`);
    const refreshGeneral = () => {
      general.querySelector(".settings-readout strong").textContent = [...general.querySelectorAll("input")].map(input => input.value.trim()).filter(Boolean).join(" · ") || "Untitled workspace";
    };
    general.oninput = refreshGeneral; refreshGeneral();
    const runtime = elementFrom(`<section class="panel settings-sample"><h2>Runtime</h2>
      <label>Refresh interval<select><option>4 seconds</option><option>10 seconds</option><option>30 seconds</option></select></label>
      <div class="settings-readout"><small>Polling preview</small><strong></strong></div></section>`);
    const interval = runtime.querySelector("select");
    interval.onchange = () => { runtime.querySelector(".settings-readout strong").textContent = "Refresh the snapshot every " + interval.value + "."; };
    interval.onchange();
    const tabs = shell.querySelector("[role=tablist]"), panels = shell.querySelector(".settings-panels");
    const compact = matchMedia("(max-width: 650px)");
    const orientTabs = () => tabs.setAttribute("aria-orientation", compact.matches ? "horizontal" : "vertical");
    compact.addEventListener("change", orientTabs); orientTabs();
    const items = [["General","settings",general], ["Telegram","signal",telegramSettings()], ["Runtime","server",runtime]];
    const buttons = [];
    function select(index, focus) {
      buttons.forEach((button, i) => {
        button.setAttribute("aria-selected", String(index === i)); button.tabIndex = index === i ? 0 : -1;
        items[i][2].hidden = i !== index;
      });
      if (focus) buttons[index].focus();
    }
    items.forEach(([name, glyph, panel], index) => {
      const key = name.toLowerCase(), button = action(name, glyph, "settings-tab");
      button.id = "setting-tab-" + key; button.setAttribute("role", "tab"); button.setAttribute("aria-controls", "setting-" + key);
      panel.id = "setting-" + key; panel.setAttribute("role", "tabpanel"); panel.setAttribute("aria-labelledby", button.id);
      button.onclick = () => select(index, false);
      button.onkeydown = event => {
        const direction = { ArrowDown: 1, ArrowUp: -1, ArrowRight: 1, ArrowLeft: -1 }[event.key];
        if (!direction && !["Home","End"].includes(event.key)) return;
        event.preventDefault();
        select(direction ? (index + direction + items.length) % items.length : event.key === "Home" ? 0 : items.length - 1, true);
      };
      buttons.push(button); tabs.append(button); panels.append(panel);
    });
    select(1, false); return shell;
  }

  function diagnostics({ demo = true, run, snapshot, failure = "", events = [], intakeOpen = true }) {
    const panel = el("section", "panel diagnostic-panel"), head = el("div", "panel-head"), heading = el("div");
    heading.append(el("h2", "", "Runtime diagnostics"), el("p", "", demo ? "Example session" : "Local Symphony runtime"));
    const state = demo ? "Replay" : failure ? (snapshot ? "Stale" : "Unavailable") : snapshot ? "Connected" : "Connecting";
    const chip = el("span", "diag-badge " + (failure ? "has-error" : "")); chip.append(el("i"), el("span", "", state));
    head.append(heading, chip);
    const rows = el("dl", "diagnostic-rows");
    pair(rows, "Session ID", run?.session || "—", "mono");
    pair(rows, "Last event", events.find(e => e.run === run?.key)?.title || "Awaiting an event");
    pair(rows, "Latest update", asciiTime(demo ? run?.at : snapshot?.at), "mono");
    pair(rows, "Agent reporting", run?.report ? "Specialist identified" : run ? "Awaiting role report" : "No active session");
    pair(rows, "Intake preview", intakeOpen ? "Open" : "Paused");
    panel.append(head, rows); return panel;
  }

  function pace(days) {
    const panel = el("article", "panel pace-card"), head = el("h3");
    head.append(icon("analytics", 16), el("span", "", "Delivery pace"));
    const counts = days.map(d => d.runs.length), total = counts.reduce((a, b) => a + b, 0);
    const value = el("div", "pace-number", (total / days.length).toFixed(1)); value.append(el("small", "", "runs / day"));
    const bars = el("div", "pace-chart"); bars.setAttribute("aria-hidden", "true");
    for (const n of counts) { const bar = el("i"); bar.style.height = (n / Math.max(...counts) * 100) + "%"; bars.append(bar); }
    panel.append(head, value, bars, el("p", "", total + " finished runs over " + days.length + " days")); return panel;
  }
  const examplePlans = {
    plan: ["Trace a pick ticket from order entry to its warehouse.", "List routing acceptance criteria and verification steps."],
    clarify: ["Resolve the fallback warehouse behavior.", "Record the acceptance criteria for mixed orders."],
    task: ["Split routing and fallback handling into owned tasks.", "Map each task to a verification step."],
    audit: ["Check the task breakdown against the routing criteria.", "Confirm the fallback warehouse before the engineering handoff."],
    implement: ["Implement ticket routing and the fallback warehouse.", "Exercise the routing cases through the order service."],
    qa: ["Send a mixed order to North and South Warehouse.", "Check the fallback item and record the results."],
    review: ["Review the routing changes and their tests.", "Return findings against this revision."],
    evaluate: ["Inspect the rendered pick ticket.", "Compare behavior with the approved routing criteria."],
    merge: ["Recheck the delivery evidence.", "Verify the merge and close the issue."]
  };
  function trace(tab, agentId, stage, model) {
    const box = el("div", "trace-body"), events = (model.events || []).filter(event => event.agent === agentId && event.run === model.run?.key);
    if (tab === "log") {
      if (!events.length) { box.append(el("p", "empty", "No activity from this agent in the selected session yet.")); return box; }
      const log = el("div", "trace-log");
      for (const event of events) {
        const row = el("div"), time = el("time", "", asciiTime(event.at)); time.dateTime = new Date(event.at).toISOString();
        row.append(time, el("strong", "", event.title)); if (event.message) row.append(el("p", "", event.message)); log.append(row);
      }
      box.append(log); return box;
    }
    if (model.source === "demo") {
      const { incoming, outgoing } = FactoryPatterns.agentStatus(agentId, model);
      const tasks = [];
      if (outgoing) tasks.push("Get a decision from " + (outgoing.to === "operator" ? "you" : agents[outgoing.to].name) + ". " + outgoing.question);
      if (incoming) tasks.push("Return the routing recommendation to " + agents[incoming.from].name + ".");
      const steps = el("ol"); for (const step of tasks.length ? tasks : examplePlans[stage.id]) steps.append(el("li", "", step));
      box.append(el("h4", "", "Example plan"), steps);
    } else {
      box.append(el("h4", "", "Expected output"), el("p", "", agents[agentId].output));
    }
    box.append(el("h4", "", "Decision summary"), el("p", "", events.find(e => e.decision)?.decision || "No decision recorded for this agent."));
    return box;
  }
  return { board, settings, intake, diagnostics, pace, trace };
})();
