(() => {
  "use strict";
  const { el, action, metric, hydrate } = FactoryUI;
  const data = FactoryData;
  const $ = id => document.getElementById(id);
  const pages = { overview: "Real-time workflow view", board: "Issue board", agents: "Agent directory", analytics: "Analytics", activity: "Event log", config: "Configuration" };
  const { asciiTime, shortDate, chart, eventRow, table, outcomes, exampleBreakdown } = FactoryPatterns;
  let view = "overview", source = "demo", range = 7, pinned = null, selectedRun = "";
  let snapshot = null, failure = "", samples = [], observed = [], generation = 0, pollTimer, request;
  const example = new URL(location.href).searchParams.get("example") || "replay";
  const replay = FactorySession.replay(render, true, example);
  const session = FactorySession.create({
    onPin(value) { pinned = value; render(); },
    onStep: replay.step, onToggle: replay.toggle,
    onAnswer: (run, request, choice) => source === "demo" && view === "overview" && replay.answer(run, request, choice),
    onRun(key) { selectedRun = key; pinned = null; render(); }
  });
  const strip = FactoryPatterns.runtimeStrip();
  const intake = FactoryWorkspace.intake(render);
  const events = FactoryEventTable.create({ initialView: "list" });
  for (const [name, element] of Object.entries({ session: session.element, runtime: strip, intake: intake.element, scope: FactoryPatterns.scopeControls(), events: events.element })) {
    document.querySelector('[data-component="' + name + '"]').replaceWith(element);
  }
  hydrate(document);
  const issueBoard = FactoryWorkspace.board({ replay, intake, canStop: () => source === "demo", onOpen: linkIssue });
  $("board").append(issueBoard.element);
  $("config").append(FactoryWorkspace.settings());
  function currentRun() {
    return source === "demo" ? replay.run : snapshot?.runs.find(r => r.key === selectedRun) ?? null;
  }
  function allEvents() { return source === "demo" ? replay.events : observed; }
  function put(id, ...children) { $(id).replaceChildren(...children); }
  function text(id, value) { if ($(id).textContent !== String(value)) $(id).textContent = value; }
  function linkIssue(id, dialog) {
    if (location.protocol === "file:") return;
    const url = new URL(location.href);
    url.searchParams.set("issue", id);
    history.replaceState(null, "", url);
    dialog.addEventListener("close", () => {
      const current = new URL(location.href);
      if (dialog.open || current.searchParams.get("issue") !== id) return;
      current.searchParams.delete("issue");
      history.replaceState(null, "", current);
    }, { once: true });
  }
  function openLinkedIssue() {
    const id = new URL(location.href).searchParams.get("issue");
    if (id && view === "board" && !document.querySelector("dialog[open]")) issueBoard.openIssue(id);
  }
  function updateElapsed() {
    const run = currentRun();
    let seconds = null;
    if (source === "demo") seconds = replay.seconds;
    else if (run?.started) {
      const end = run.kind === "blocked" ? run.blockedAt : failure ? snapshot.at : Date.now();
      if (end) seconds = (end - run.started) / 1000;
    }
    text("elapsed", data.timer(seconds));
  }

  function navigate(focus) {
    const next = location.hash === "#main" ? view : location.hash.slice(1);
    if (next !== view && Object.hasOwn(pages, next)) document.querySelector("dialog[open]")?.close();
    view = Object.hasOwn(pages, next) ? next : "overview";
    text("page-title", pages[view]);
    text("page-context", { overview: "Example inventory workflow", agents: "Specialists in the Example inventory workflow",
      analytics: "Run performance and token usage for Inventory", activity: "Agent handoffs and runtime updates for Inventory",
      board: "Inventory issues and milestones · Sample board", config: "Notification settings · Template preview" }[view]);
    document.title = pages[view] + " · Software Factory";
    for (const link of document.querySelectorAll("[data-view]")) {
      if (link.dataset.view === view) link.setAttribute("aria-current", "page");
      else link.removeAttribute("aria-current");
    }
    for (const id of Object.keys(pages)) $(id).hidden = id !== view;
    render();
    if (focus) { $("main").focus({ preventScroll: true }); window.scrollTo(0, 0); }
  }

  function drawNotice() {
    const notice = $("notice");
    const message = source === "demo" ? "" : failure ? (snapshot ? "Showing the last snapshot. " : "") + failure
      : snapshot ? snapshot.notice : "Connecting to the local Symphony runtime…";
    if (notice.dataset.message === message) return;
    notice.dataset.message = message;
    notice.hidden = !message;
    notice.replaceChildren(...FactoryPatterns.noticeContent(message));
    if (source === "live" && failure && location.protocol !== "file:") {
      const retry = action("Retry connection", "replay", "text-action");
      retry.onclick = reconnect;
      notice.append(retry);
    }
    if (source === "live" && location.protocol === "file:") {
      const link = el("a", "text-action", "Open live preview");
      link.href = "http://127.0.0.1:4173/?source=live"; notice.append(link);
    }
  }

  function drawHeader() {
    const run = currentRun();
    const counts = source === "demo" ? { running: Number(run.kind === "running"), blocked: Number(run.kind === "blocked") } : snapshot?.counts;
    FactoryPatterns.updateRuntime(strip, run, counts);
    $("source").closest(".view-controls").hidden = ["board", "config"].includes(view);
    $("range-field").hidden = source !== "demo" || !["analytics", "overview"].includes(view);
    $("live-period").hidden = source !== "live" || !["analytics", "overview"].includes(view);
    $("source").value = source;
    updateElapsed();
    drawNotice();
  }

  function runtimeMetrics() {
    const t = snapshot?.totals;
    const turns = snapshot?.runs.filter(r => r.kind === "running" && Number.isFinite(r.turns));
    return [
      { label: "Worker time", value: data.duration(t?.seconds_running), note: "Accumulated runtime", icon: "clock" },
      { label: "Active turns", value: snapshot ? String(turns.reduce((n, r) => n + r.turns, 0)) : "—", note: "Across running issues", icon: "activity" },
      { label: "Retry queue", value: String(snapshot?.counts.retrying ?? "—"), note: "Scheduled attempts", icon: "replay" },
      { label: "Tokens used", value: data.compact(t?.total_tokens), note: "Runtime total", icon: "token" }
    ];
  }
  function drawMetrics(days) {
    const items = source === "demo" ? data.exampleMetrics(days) : runtimeMetrics();
    put(view + "-metrics", ...items.map(metric));
  }

  function tokenBuckets(days) {
    if (source === "demo") return FactoryPatterns.exampleBuckets(days);
    const buckets = [];
    for (let i = 1; i < samples.length; i++) {
      const a = samples[i - 1], b = samples[i];
      if (![a.input,a.output,b.input,b.output].every(Number.isFinite) || b.input < a.input || b.output < a.output) continue;
      buckets.push({ ...b, input: b.input - a.input, output: b.output - a.output, name: asciiTime(b.at), label: asciiTime(b.at).slice(3) });
    }
    return buckets.slice(-12);
  }
  function chartScope(days) {
    return source === "demo" ? shortDate.format(days[0].at) + " – " + shortDate.format(days.at(-1).at) + " · Example history" : "Changes between recent runtime snapshots";
  }
  function drawOverview(days) {
    drawMetrics(days);
    session.update({ run: currentRun(), events: allEvents(), source, snapshot, failure, pinned, selectedRun, frame: replay.frame, playing: replay.playing });
    put("diagnostics", FactoryWorkspace.diagnostics({ demo: source === "demo", run: currentRun(), snapshot, failure, events: allEvents(), intakeOpen: intake.open }));
    const events = allEvents().filter(e => e.run === currentRun()?.key).slice(0,3);
    text("activity-scope", currentRun()?.issue || "Selected session");
    put("recent-events", ...(events.length ? events.map(e => eventRow(e, false)) : [el("p", "empty", "No events have been reported for this session.")]));
  }
  function drawAnalytics(days) {
    drawMetrics(days); put("analytics-chart", chart(tokenBuckets(days)));
    $("analytics-pace").hidden = source !== "demo";
    if (source === "demo") put("analytics-pace", FactoryWorkspace.pace(days));
    let splits, rows, headers;
    if (source === "demo") {
      const example = exampleBreakdown(days);
      ({ splits, headers, rows } = example);
      text("outcome-title", "Run outcomes"); text("outcome-scope", example.count + " finished runs");
      text("breakdown-title", "Daily breakdown");
    } else {
      text("outcome-title", "Current sessions"); text("outcome-scope", "Latest runtime snapshot");
      const c = snapshot?.counts;
      splits = [["Running", c?.running, "input-fill"], ["Blocked", c?.blocked, "waiting-fill"], ["Retrying", c?.retrying, "output-fill"]];
      headers = ["Observed at", "Running", "Blocked", "Retrying", "Input tokens", "Output tokens"];
      rows = [...samples].reverse().map(s => [asciiTime(s.at), s.running, s.blocked, s.retrying, data.compact(s.input), data.compact(s.output)]);
      text("breakdown-title", "Observed snapshots");
    }
    put("outcomes", ...outcomes(splits));
    put("breakdown", rows.length ? table(headers, rows) : el("p", "empty", "Waiting for the first runtime snapshot."));
  }

  function drawDirectory() {
    FactoryPatterns.drawDirectory($("directory"), $("agent-count"), $("agent-search").value, { source, run: currentRun(), events: allEvents() });
  }

  function render() {
    const focus = document.activeElement;
    const days = source === "demo" ? data.exampleDays(range) : [];
    drawHeader();
    if (view === "overview") drawOverview(days);
    if (view === "board") issueBoard.update();
    if (view === "analytics") drawAnalytics(days);
    if (view === "activity") events.update(allEvents(), source === "demo" ? "Events through the current replay position" : "Updates observed while this preview is connected");
    if (view === "agents" && !$("details")?.open) drawDirectory();
    for (const p of document.querySelectorAll(".chart-period")) p.textContent = chartScope(days);
    if (focus && !focus.isConnected) {
      const container = $(view);
      let target = focus.id ? $(focus.id) : null;
      for (const attr of ["stage","agent","bucket"]) {
        if (focus.dataset[attr]) target = container.querySelector("[data-" + attr + '="' + CSS.escape(focus.dataset[attr]) + '"]');
      }
      if (!target && focus.id === "follow-session") target = $("graph").querySelector('[aria-pressed="true"]');
      target?.focus({ preventScroll: true });
    }
  }

  $("range").onchange = event => { range = Number(event.target.value); render(); };
  $("on-duty").onclick = () => {
    const showDuty = () => {
      pinned = null; render();
      const target = currentRun()?.requests?.at(-1)?.to;
      if (target === "operator") session.openRequest($("on-duty"));
      else if (target) session.inspectAgent(target);
    };
    if (view === "overview") showDuty();
    else { window.addEventListener("hashchange", showDuty, { once: true }); location.hash = "overview"; }
  };
  $("agent-search").oninput = drawDirectory;
  $("workflow-source").onclick = event => FactoryPatterns.workflowDefinition(event.currentTarget);
  window.addEventListener("hashchange", () => { navigate(true); openLinkedIssue(); });

  function remember(next) {
    const known = new Map(observed.map(e => [e.key,e]));
    next.runs.flatMap(data.runtimeEvents).forEach(e => known.set(e.key,e));
    observed = [...known.values()].sort((a,b) => b.at - a.at).slice(0,150);
    const point = { at: next.at, ...next.counts, input: next.totals.input_tokens, output: next.totals.output_tokens };
    if (!samples.length || samples.at(-1).at !== point.at) samples = [...samples.slice(-59), point];
  }
  function cancelPoll() {
    generation++; clearTimeout(pollTimer); request?.abort(); request = null;
  }
  async function poll(version) {
    if (version !== generation || source !== "live") return;
    request = new AbortController();
    const controller = request, timeout = setTimeout(() => controller.abort(), 6500);
    try {
      const response = await fetch("/api/v1/state", { cache: "no-store", signal: controller.signal, headers: { Accept: "application/json" } });
      if (!response.ok) throw new Error("The runtime connection returned HTTP " + response.status + ".");
      const next = data.runtimeState(await response.json());
      if (version !== generation) return;
      remember(next); snapshot = next; failure = "";
      if (!next.runs.some(r => r.key === selectedRun)) {
        const nextKey = next.runs[0]?.key || "";
        if (nextKey !== selectedRun) { selectedRun = nextKey; pinned = null; }
      }
    } catch (error) {
      if (version !== generation) return;
      failure = error.name === "AbortError" ? "The runtime connection timed out." : String(error.message || "The runtime connection failed.");
    } finally {
      clearTimeout(timeout);
      if (version === generation) { request = null; render(); pollTimer = setTimeout(() => poll(version), 4000); }
    }
  }
  function reconnect() {
    cancelPoll();
    if (location.protocol === "file:") { failure = "Launch the local preview server to connect to Symphony."; render(); return; }
    poll(generation);
  }
  function chooseSource(next) {
    cancelPoll();
    source = next === "live" ? "live" : "demo";
    pinned = null; selectedRun = ""; snapshot = null; failure = ""; samples = []; observed = [];
    if (source === "live") replay.pause();
    events.reset();
    const url = new URL(location.href);
    if (source === "live") url.searchParams.set("source", "live"); else url.searchParams.delete("source");
    if (location.protocol !== "file:") history.replaceState(null, "", url);
    render(); if (source === "live") reconnect();
  }
  $("source").onchange = e => chooseSource(e.target.value);
  setInterval(() => {
    if (source === "demo") replay.tick();
    updateElapsed();
  }, 500);
  navigate(false);
  window.addEventListener("load", () => { if (Object.hasOwn(pages, location.hash.slice(1))) window.scrollTo(0, 0); }, { once: true });
  if (new URL(location.href).searchParams.get("source") === "live") chooseSource("live");
  openLinkedIssue();
})();
