(() => {
  "use strict";
  const { stages } = FactoryWorkflow;
  const { el, icon, iconNames, action, metric, station, states, hydrate, option } = FactoryUI;
  const data = FactoryData, patterns = FactoryPatterns, workspace = FactoryWorkspace;
  const $ = id => document.getElementById(id);
  hydrate(document);

  const descriptions = {
    foundations: "Color, typography, shape and iconography used throughout the dashboard.",
    navigation: "Workspace views, runtime counters, selectors and button states.",
    buttons: "Dashboard and form actions, validation, intake and run controls.",
    workflow: "Follow the steps, see who owes a reply and resolve an example decision.",
    agents: "Select a specialist to see its definition, workflow stages and expected output.",
    metrics: "Compare run performance, delivery pace and token usage.",
    tables: "Inspect individual events or compare daily totals.",
    board: "Inspect a checkpoint, compare saved runs or try stopping an example run.",
    activity: "Recent events, runtime diagnostics and connection states.",
    config: "Explore workspace settings, project setup, switch feedback and host connections."
  };
  const links = [...document.querySelectorAll(".library-index nav a")];
  const mobile = document.querySelector(".mobile-index select");
  for (const link of links) mobile.append(option(link.hash.slice(1), link.textContent.trim()));
  let section = "tables";
  function navigate(userAction = false) {
    const key = location.hash.slice(1);
    if (key === "specimens") { $("specimens").focus(); return; }
    if (key !== section && Object.hasOwn(descriptions, key)) document.querySelector("dialog[open]")?.close();
    section = Object.hasOwn(descriptions, key) ? key : "tables";
    for (const link of links) {
      if (link.hash === "#" + section) {
        link.setAttribute("aria-current", "page");
        $("group-title").textContent = link.textContent.trim();
      } else link.removeAttribute("aria-current");
    }
    mobile.value = section;
    for (const group of document.querySelectorAll(".system-group")) group.hidden = group.id !== section;
    $("sample-label").hidden = section === "foundations";
    $("group-description").textContent = descriptions[section];
    document.title = $("group-title").textContent + " · Design system · Symphony";
    if (section !== "workflow" && replay.playing) { replay.pause(); drawSession(); }
    if (userAction) {
      $("specimens").focus({ preventScroll: true });
      window.scrollTo(0, 0);
    }
  }
  mobile.onchange = () => { location.hash = mobile.value; };
  window.addEventListener("hashchange", () => navigate(true));

  const log = data.exampleEvents(data.frames.length - 1, "2");
  const lastAt = log[0].at;
  const tableEvents = [
    { key: "printer-feedback", run: "printer", issue: "INV-256", title: "Fallback decision requested", message: "Confirm how an offline printer appears in the fulfillment queue.",
      agent: "product-manager", stage: "clarify", status: "waiting", kind: "Feedback", at: lastAt - 25000 },
    { key: "queue-verified", run: "queue", issue: "INV-244", title: "Fulfillment queue verified", message: "The queue passed its final acceptance check.",
      agent: "qa", stage: "qa", status: "complete", kind: "Handoff", at: lastAt - 97000 }, ...log
  ].sort((a, b) => b.at - a.at);
  const ledger = FactoryEventTable.create();
  $("ledger-example").append(ledger.element);
  ledger.update(tableEvents, "Handoffs and reported agent states across three example issues");
  const daily = patterns.exampleBreakdown(data.exampleDays(3));
  $("daily-sample").append(patterns.table(daily.headers, daily.rows));

  const strip = patterns.runtimeStrip(), scope = patterns.scopeControls();
  const intake = workspace.intake(drawSession);
  $("intake-example").replaceWith(intake.element);
  $("runtime-example").replaceWith(strip); $("scope-example").append(scope);
  $("source").querySelector('[value="live"]').textContent = "Runtime sample";
  function drawScope() {
    const sample = $("source").value === "live";
    $("range-field").hidden = sample; $("live-period").hidden = !sample;
    $("scope-caption").textContent = sample ? "Runtime totals use the most recent snapshot." : "Example history for the last " + $("range").value + " days.";
  }
  $("source").onchange = $("range").onchange = drawScope; drawScope();
  $("on-duty").onclick = () => {
    const showDuty = () => {
      const target = Object.hasOwn(data.examples, mode) && replay.run.requests.at(-1)?.to;
      if (target === "operator") session.openRequest($("on-duty"));
      else if (target) session.inspectAgent(target);
    };
    if (section === "workflow") showDuty();
    else { window.addEventListener("hashchange", showDuty, { once: true }); location.hash = "workflow"; }
  };

  let pinned = null, exampleRunKey = "", mode = "replay";
  const replay = FactorySession.replay(drawSession);
  const issueBoard = workspace.board({ replay, intake });
  $("board").append(issueBoard.element);
  for (const [id, label] of [["INV-248", "Warehouse routing run"], ["DEMO-180", "Saved sign-in work"], ["INV-253", "New issue"]]) {
    const button = action(label, "inspect");
    button.setAttribute("aria-haspopup", "dialog");
    button.onclick = () => issueBoard.openIssue(id, button);
    $("issue-examples").append(button);
  }
  const session = FactorySession.create({
    onPin(id) { pinned = id; drawSession(); }, onStep: replay.step, onToggle: replay.toggle,
    onAnswer: (run, request, choice) => section === "workflow" && Object.hasOwn(data.examples, mode) && replay.answer(run, request, choice),
    onRun(key) { exampleRunKey = key; pinned = null; drawSession(); }
  });
  $("workflow-example").replaceWith(session.element);
  function drawSession() {
    issueBoard.update();
    const demo = Object.hasOwn(data.examples, mode), first = demo ? replay.run : data.exampleRun(data.examples.replay);
    let run = first, events = demo ? replay.events : data.exampleEvents(data.examples.replay);
    let snapshot = null, counts = { running: Number(first.kind === "running"), blocked: Number(first.kind === "blocked") };
    if (!demo) {
      const other = { ...data.exampleRun(4), key: "offline-printers", session: "example-printers", issue: "INV-256", title: "Show offline printers",
        kind: "blocked", activity: "Waiting for an operator decision.", report: null, requests: [], receipt: null };
      const runs = mode === "multiple" ? [first, other] : mode === "unreported" ? [other] : [];
      run = runs.find(r => r.key === exampleRunKey) || runs[0] || null;
      counts = { running: runs.filter(r => r.kind === "running").length, blocked: runs.filter(r => r.kind === "blocked").length };
      snapshot = { runs, at: first.at, counts };
      events = run === first ? events : [];
    }
    session.update({ run, events, snapshot, source: demo ? "demo" : "live", selectedRun: run?.key, pinned, frame: replay.frame, playing: demo && replay.playing });
    patterns.updateRuntime(strip, run, counts);
    $("elapsed").textContent = run ? data.timer(demo ? replay.seconds : (run.at - run.started) / 1000) : "—";
    $("diagnostics-example").replaceChildren(workspace.diagnostics({ demo, run, snapshot, events, intakeOpen: intake.open }));
  }
  $("session-example").onchange = event => {
    mode = event.target.value; pinned = null; exampleRunKey = "";
    if (Object.hasOwn(data.examples, mode)) replay.reset(mode);
    else { replay.pause(); drawSession(); }
  };
  $("workflow-definition").onclick = event => patterns.workflowDefinition(event.currentTarget);
  drawSession();
  setInterval(() => {
    if (section === "workflow" && replay.playing) { replay.tick(); $("elapsed").textContent = data.timer(replay.seconds); }
  }, 500);
  for (const state of Object.keys(states)) {
    const node = station(stages[3], state);
    node.removeAttribute("aria-pressed"); node.setAttribute("aria-haspopup", "dialog");
    node.onclick = () => patterns.profile("auditor", node); $("stations").append(node);
  }

  function directory() { patterns.drawDirectory($("directory"), $("agent-count"), $("agent-search").value); }
  $("agent-search").oninput = directory; directory();
  function metrics() {
    const days = data.exampleDays(Number($("metric-range").value)), history = patterns.exampleBreakdown(days);
    $("metric-examples").replaceChildren(...data.exampleMetrics(days).map(metric));
    $("chart-example").replaceChildren(patterns.chart(patterns.exampleBuckets(days)));
    $("chart-range").textContent = patterns.shortDate.format(days[0].at) + " – " + patterns.shortDate.format(days.at(-1).at);
    $("outcome-count").textContent = history.count + " finished runs";
    $("outcome-example").replaceChildren(...patterns.outcomes(history.splits)); $("pace-example").replaceChildren(workspace.pace(days));
  }
  $("metric-range").onchange = metrics; metrics();
  $("settings-example").append(workspace.settings());
  $("buttons").append(FactoryManagerUI.buttonExamples());

  function managerExample() {
    const profile = (id, name, owner) => ({
      id, name, repository: "/Users/operator/dev/" + id, repository_key: id,
      origin: "https://github.com/example/" + id + ".git", base_branch: "main",
      workflow: "software-factory-v1.md", delivery_policy: { completion: "working-tree" },
      intake_owner: owner, linear_project: id + "-123456", linear_name: name,
      connection_id: "example-team", promote_backlog: false
    });
    const inventory = profile("inventory", "Inventory", "symphony");
    const dispatch = profile("dispatch", "Dispatch", "external");
    const active = (project, intake = "enabled") => ({
      project: project.id, name: project.name, owner: project.intake_owner,
      dashboard: null, available: true, intake, run: null
    });
    const transition = (project, issue = "INV-248") => ({
      id: "example-switch", project: project.id, owner: project.intake_owner, phase: "draining",
      message: "Waiting for the current Symphony run to finish.", issue, work_phase: "running", can_cancel: true
    });
    const pairing = (profile, available) => ({
      configured: !!profile, available, profile,
      message: available ? "Using the example private chat."
        : profile ? "Shared pairing saved. The Telegram receiver is unavailable." : null
    });
    let sample;
    function selectExample(mode) {
      const firstTime = mode === "telegram-setup";
      const configured = mode !== "empty" && !firstTime;
      sample = {
        revision: 1, csrf: "example",
        profiles: mode === "empty" ? [] : [inventory, dispatch],
        connections: mode === "empty" ? [] : [{ id: "example-team", name: "Example team" }],
        active: mode === "empty" || firstTime ? null : active(mode === "confirmed" ? dispatch : inventory,
          ["confirmed", "waiting"].includes(mode) ? "paused" : "enabled"),
        transition: mode === "waiting" ? transition(dispatch) : null,
        telegram: pairing(configured ? inventory.id : null, configured && mode !== "telegram-unavailable")
      };
      if (mode === "unavailable") Object.assign(sample.active, { available: false, intake: "unavailable" });
    }
    selectExample("ready");
    const example = FactoryManagerUI.mount($("manager-example"), {
      read: async () => structuredClone(sample),
      async send(route, payload) {
        if (route === "inspect") {
          const id = payload.repository.split("/").at(-1) || "example";
          const saved = sample.profiles.find(item => item.repository === payload.repository);
          const draft = { ...(saved || profile(id, id, "symphony")), repository: payload.repository, inspection: "example-inspection" };
          return { inspection: { draft, missing_ignore: saved ? [] : ["/.ai/worktrees/"], workflow_exists: !!saved } };
        }
        if (route === "validate") {
          const id = payload.profile.linear_project.split("/").filter(part => part && part !== "overview").at(-1);
          const missing = id === "missing-states" ? ["Blocked"] : [];
          return { validation: {
            name: payload.profile.linear_name || payload.profile.name,
            slug: id, url: "https://linear.app/example/project/" + encodeURIComponent(id) + "/overview",
            states: ["Backlog", "Todo", "In Progress", "In Review", "Done", ...(!missing.length ? ["Blocked"] : [])],
            missing_states: missing, valid: !missing.length, validation: "example-validation"
          } };
        }
        if (route === "save") {
          const { inspection, validation, ...saved } = payload.profile;
          sample.profiles = [...sample.profiles.filter(item => item.id !== saved.id), saved];
        }
        if (route === "connections") sample.connections.push({ name: payload.name, id: "example-" + sample.connections.length });
        if (route === "rename-connection") sample.connections.find(item => item.id === payload.connection_id).name = payload.name;
        if (route === "telegram") {
          sample.telegram = pairing(payload.profile, sample.telegram.available || !sample.telegram.configured);
        }
        if (route === "activate") {
          const chosen = sample.profiles.find(item => item.id === payload.project);
          sample.active = sample.active ? { ...sample.active, intake: "paused" } : active(chosen, "paused");
          if (sample.active.project !== chosen.id) sample.transition = transition(chosen);
        }
        if (route === "cancel") sample.transition = null;
        sample.revision++;
        return { state: structuredClone(sample) };
      }
    });
    $("manager-example-state").onchange = event => {
      const mode = event.target.value;
      selectExample(mode);
      if (mode.startsWith("telegram-")) example.settingsTab("telegram");
      $("manager-telegram-help").open = mode === "telegram-setup";
      void example.refresh();
    };
  }
  managerExample();
  const recent = data.exampleEvents(5);
  $("compact-activity").append(...recent.slice(0,3).map(e => patterns.eventRow(e, false)));
  $("full-activity").append(...recent.slice(0,2).map(e => patterns.eventRow(e, true)));

  const notes = { loading: "Connecting to the local Symphony runtime…", stale: "Showing the last snapshot. The runtime is temporarily unavailable.",
    error: "The runtime connection timed out.", empty: "No running, blocked or retrying issues.", ready: "Connected. The latest sample snapshot is available." };
  function feedback() {
    const state = $("feedback-state").value, box = el("div", state === "empty" ? "empty" : "notice");
    let retry;
    if (state === "error" || state === "stale") {
      retry = action("Retry preview", "replay", "text-action");
      retry.onclick = () => { $("feedback-state").value = "ready"; feedback(); $("feedback-state").focus(); };
    }
    box.replaceChildren(...patterns.noticeContent(notes[state], retry));
    if (state === "ready") box.classList.add("feedback-ready");
    $("feedback-example").replaceChildren(box);
  }
  $("feedback-state").onchange = feedback; feedback();
  const open = action("Inspect agent", "inspect", "button button-primary"); open.onclick = () => patterns.profile("auditor", open);
  const secondary = action("Workflow definition", "book"); secondary.onclick = () => patterns.workflowDefinition(secondary);
  const disabled = action("Previous event", "prev"); disabled.disabled = true;
  $("action-examples").append(open, secondary, disabled);

  const tokens = [["Surface","surface"],["Ink","ink"],["Canvas","canvas"],["Accent","orange"],["Active","blue"],["Waiting","yellow"],["Success","green"],["Failure","red"]];
  const css = getComputedStyle(document.documentElement);
  for (const [name, token] of tokens) {
    const fig = el("figure"), color = el("i"), caption = el("figcaption");
    color.style.backgroundColor = "var(--" + token + ")";
    caption.append(el("strong", "", name), el("code", "", css.getPropertyValue("--" + token).trim().toUpperCase()));
    fig.append(color, caption); $("palette").append(fig);
  }
  for (const n of [4, 8, 12, 16, 24, 32]) {
    const item = el("div"), mark = el("i"); mark.style.width = n + "px"; item.append(mark, el("span", "", n + " px")); $("spacing").append(item);
  }
  for (const name of iconNames) {
    const item = el("div"); item.append(icon(name, 20), el("small", "", name.replace(/([A-Z])/g, " $1").toLowerCase())); $("icons").append(item);
  }
  navigate();
  window.addEventListener("load", () => { if (Object.hasOwn(descriptions, location.hash.slice(1))) window.scrollTo(0, 0); }, { once: true });
})();
