window.FactoryData = (() => {
  const { agents, stages } = FactoryWorkflow;
  const pmRequest = {
    id: "review-missing-station", stage: "audit", from: "auditor", to: "product-manager",
    question: "What should happen to an item with no assigned warehouse?",
    context: "The audit found that the routing plan leaves this case open. Product is preparing a recommendation."
  };
  const ownerRequest = {
    id: "missing-station-policy-v1", stage: "audit", from: "product-manager", to: "operator",
    question: "Where should an item go when it has no assigned warehouse?",
    context: "The Auditor needs a routing rule before Engineering can begin. Your choice applies to items without a warehouse assignment.",
    options: [
      { id: "1", label: "Send it to the central warehouse", description: "Keep the ticket moving. The central team can review and reroute the item." },
      { id: "2", label: "Hold it for a shift lead", description: "Keep the item in a review queue until a shift lead assigns it. Other items on the order can proceed." },
      { id: "3", label: "Ask the dispatcher to assign a warehouse", description: "Hold the order until the dispatcher chooses a warehouse for each item." }
    ],
    recommended: "1"
  };
  const writtenRequest = {
    id: "missing-station-name-v1", stage: "audit", from: "auditor", to: "operator",
    question: "What is the name of the fallback warehouse?",
    context: "Product confirmed that unassigned items need a fallback warehouse. The Auditor needs the name staff will see on the pick ticket.",
    inputLabel: "Warehouse name"
  };
  const frames = [
    ["plan", "planner", "working", 0, "Started delivery plan", "Defining how a pick ticket reaches the correct warehouse."],
    ["clarify", "product-manager", "working", 168, "Product scope clarified", "Confirming what the warehouse team sees when a routing rule is missing."],
    ["task", "tasker", "working", 417, "Task breakdown started", "Splitting routing, fallback behavior and verification into owned tasks."],
    ["audit", "auditor", "working", 768, "Readiness audit started", "Checking the task breakdown against the warehouse routing acceptance criteria."],
    ["audit", "auditor", "waiting", 824, "Auditor requested a product decision", pmRequest.question, [pmRequest]],
    ["audit", "auditor", "waiting", 962, "Product manager requested your decision", ownerRequest.question, [pmRequest, ownerRequest]],
    ["implement", "dotnet", "working", 1103, "Backend implementation started", "Implementing the agreed routing policy in the order service."],
    ["qa", "qa", "working", 1962, "Verification started", "Testing mixed orders and items without an assigned warehouse."],
    ["review", "code-reviewer", "working", 2371, "Code review started", "Reviewing isolation and the routing tests with the staff engineer."],
    ["evaluate", "product-designer", "working", 2643, "Acceptance review started", "Checking the rendered pick ticket with the product manager."],
    ["merge", "coordinator", "working", 2860, "Final checks started", "Confirming the final reviews and required checks on the merge candidate."],
    ["merge", "coordinator", "complete", 3000, "Session completed", "The coordinator verified the merge and recorded the issue outcome."]
  ].map(([stage, agent, status, seconds, title, activity, requests = []]) => ({ stage, agent, status, seconds, title, activity, requests }));
  const examples = {
    replay: frames.findIndex(f => f.stage === "audit"),
    "agent-wait": frames.findIndex(f => f.requests.includes(pmRequest)),
    "your-input": frames.findIndex(f => f.requests.includes(ownerRequest)),
    "written-answer": frames.findIndex(f => f.requests.includes(ownerRequest))
  };

  const exampleStart = new Date();
  exampleStart.setDate(exampleStart.getDate() - 1);
  exampleStart.setHours(10, 24, 0, 0);
  const key = "INV-248/example-routing";

  function frameAt(index, written) {
    const frame = frames[index];
    if (!written || index !== examples["your-input"]) return frame;
    return { ...frame, requests: [writtenRequest], title: "Auditor requested the warehouse name", activity: writtenRequest.question };
  }
  function answerFor(request, value) {
    if (request.options) return request.options.find(o => o.id === value);
    const reply = typeof value?.text === "string" ? value.text.trim() : "";
    return request.inputLabel && reply ? { id: "written", label: reply, description: "Use this warehouse for unassigned items." } : null;
  }
  function exampleRun(index, response, written = false) {
    const frame = frameAt(index, written), question = written ? writtenRequest : ownerRequest;
    const answer = index >= examples["your-input"] ? answerFor(question, response) : null;
    const justAnswered = Boolean(answer && frame.requests.includes(question));
    const status = justAnswered ? "working" : frame.status;
    const requests = justAnswered ? [] : frame.requests;
    const waitingForOwner = requests.some(request => request.to === "operator");
    const activity = justAnswered ? "Reviewing your decision with Product before the engineering handoff." : frame.activity;
    const latestEventOffset = justAnswered ? 2 : requests.at(-1) === pmRequest ? 1 : 0;
    const stageIndex = stages.findIndex(s => s.id === frame.stage);
    return {
      key, issue: "INV-248", title: "Route pick tickets by warehouse", session: "example-routing",
      requests, receipt: answer ? { request: question, answer } : null,
      kind: waitingForOwner ? "blocked" : status === "complete" ? "finished" : "running",
      started: +exampleStart, activity, at: +exampleStart + frame.seconds * 1000 + latestEventOffset,
      report: { stage: frame.stage, agent: frame.agent, status, activity, at: +exampleStart + frame.seconds * 1000,
        from: frames.slice(0, index).findLast(f => f.stage !== frame.stage)?.agent,
        completed: stages.slice(0, stageIndex + Number(frame.status === "complete")).map(s => s.id) }
    };
  }

  function exampleEvents(index, response, written = false) {
    const decisions = { 1: "Mixed orders will route each item to its own warehouse.", 3: "Keep the readiness audit open until the fallback warehouse is confirmed.",
      9: "The pick ticket meets the routing acceptance criteria.",
      11: "The verified merge closes the delivery issue." };
    const events = frames.slice(0, index + 1).map((_, i) => {
      const f = frameAt(i, written), boundary = i === 0 || i === frames.length - 1;
      return { key: String(i), run: key, issue: "INV-248", title: f.title, message: f.activity,
        agent: f.requests.at(-1)?.from || f.agent, status: f.status, stage: f.stage, decision: decisions[i],
        at: +exampleStart + f.seconds * 1000, kind: f.requests.length ? "Feedback" : boundary ? "Session" : "Handoff" };
    });
    if (index >= examples["agent-wait"]) events.push({
      key: "pm-review", run: key, issue: "INV-248", agent: "product-manager", stage: "audit", kind: "Feedback", status: "working",
      at: +exampleStart + frames[examples["agent-wait"]].seconds * 1000 + 1, title: "Product manager began the routing review",
      message: "Comparing warehouse throughput and the cost of holding an unassigned item."
    });
    if (index >= examples["your-input"]) {
      const question = written ? writtenRequest : ownerRequest, answer = answerFor(question, response);
      if (answer) {
        const at = +exampleStart + frames[examples["your-input"]].seconds * 1000 + 1;
        events.push({ key: question.id, run: key, issue: "INV-248", agent: null, actor: "operator", stage: "audit",
          kind: "Decision", status: "complete", at, title: written ? "You supplied the warehouse name" : "You answered the routing question", message: answer.label + ". " + answer.description });
        events.push({ key: "audit-resumed", run: key, issue: "INV-248", agent: "auditor", stage: "audit",
          kind: "Feedback", status: "working", at: at + 1, title: "Auditor resumed the review",
          message: (written ? "You named the fallback warehouse. " : "Product relayed your choice. ") + answer.label + ".", decision: answer.label + ". " + answer.description });
      }
    }
    return events.sort((a,b) => b.at - a.at);
  }

  // Deterministic example history, separate from the session being replayed.
  const counts = [3, 6, 5, 7, 4, 2, 5, 4, 7, 5, 8, 6, 3, 7];
  function exampleDays(range) {
    return counts.map((count, d) => {
      const date = new Date();
      date.setDate(date.getDate() - counts.length + d);
      date.setHours(12, 0, 0, 0);
      const runs = Array.from({ length: count }, (_, i) => ({
        ok: !(i === 1 && [2, 5, 8, 11, 13].includes(d)),
        seconds: 750 + ((i * 173 + d * 97) % 1120),
        input: 7100 + ((i * 1021 + d * 917) % 7700),
        output: 2000 + ((i * 389 + d * 621) % 5200)
      }));
      return { at: +date, runs, input: sum(runs, "input"), output: sum(runs, "output") };
    }).slice(-range);
  }

  function sum(items, property) { return items.reduce((n, item) => n + item[property], 0); }
  function median(values) {
    if (!values.length) return 0;
    const sorted = [...values].sort((a, b) => a - b), middle = Math.floor(sorted.length / 2);
    return sorted.length % 2 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2;
  }
  const compactNumber = new Intl.NumberFormat("en", { notation: "compact", maximumFractionDigits: 1 });
  function compact(value) { return Number.isFinite(value) ? compactNumber.format(value) : "—"; }
  function duration(seconds) {
    if (!Number.isFinite(seconds)) return "—";
    const n = Math.max(0, Math.floor(seconds));
    if (n >= 3600) return Math.floor(n / 3600) + "h " + Math.floor(n % 3600 / 60) + "m";
    return n >= 60 ? Math.floor(n / 60) + "m " + (n % 60) + "s" : n + "s";
  }
  function timer(seconds) {
    if (!Number.isFinite(seconds)) return "—";
    const n = Math.max(0, Math.floor(seconds));
    const pad = value => String(value).padStart(2, "0");
    return (n >= 3600 ? Math.floor(n / 3600) + ":" : "") + pad(Math.floor(n % 3600 / 60)) + ":" + pad(n % 60);
  }
  function exampleMetrics(days) {
    const runs = days.flatMap(d => d.runs), completed = runs.filter(r => r.ok).length;
    return [
      { label: "Completed runs", value: String(completed), note: "of " + runs.length + " finished runs", icon: "checkCircle", tone: "green", series: days.map(d => d.runs.filter(r => r.ok).length) },
      { label: "Success rate", value: (100 * completed / runs.length).toFixed(1) + "%", note: "Successful run outcomes", icon: "flag", tone: "blue", series: days.map(d => d.runs.filter(r => r.ok).length / d.runs.length) },
      { label: "Median runtime", value: duration(median(runs.map(r => r.seconds))), note: "Per finished run", icon: "clock", tone: "amber", series: days.map(d => median(d.runs.map(r => r.seconds))) },
      { label: "Tokens used", value: compact(sum(runs, "input") + sum(runs, "output")), note: "Input and output", icon: "token", tone: "violet", series: days.map(d => d.input + d.output) }
    ];
  }

  function timestamp(value) {
    const parsed = typeof value === "string" ? Date.parse(value) : NaN;
    return Number.isFinite(parsed) ? parsed : null;
  }
  function reportFor(entry, kind) {
    const r = entry.factory;
    if (!r || r.issue_identifier !== entry.issue_identifier || !entry.session_id ||
        entry.session_id === "n/a" || r.session_id !== entry.session_id) return null;
    const stage = stages.find(s => s.id === r.stage);
    const at = timestamp(r.reported_at);
    if (!stage?.team.includes(r.agent) || !["working", "waiting", "complete", "idle"].includes(r.status) ||
        at === null || (timestamp(entry.started_at) ?? 0) > at) return null;
    if (kind === "blocked" && r.status === "working" && (timestamp(entry.blocked_at) ?? 0) >= at) return null;
    return { stage: stage.id, agent: r.agent, status: r.status, at, from: Object.hasOwn(agents, r.handoff_from) ? r.handoff_from : null,
      activity: typeof r.activity === "string" ? r.activity : "",
      completed: stages.filter(s => Array.isArray(r.completed_stages) && r.completed_stages.includes(s.id)).map(s => s.id) };
  }
  function runtimeState(raw) {
    if (!raw || raw.error || ![raw.running, raw.blocked, raw.retrying].every(Array.isArray) || !raw.codex_totals) {
      throw new Error(raw?.error?.message || "The runtime returned an incomplete snapshot.");
    }
    const runs = [];
    for (const [entries, kind] of [[raw.running, "running"], [raw.blocked, "blocked"], [raw.retrying, "retrying"]]) {
      for (const e of entries) {
        if (typeof e?.issue_identifier !== "string") continue;
        const session = e.session_id && e.session_id !== "n/a" ? e.session_id : null;
        const report = reportFor(e, kind);
        runs.push({
          key: JSON.stringify([e.issue_identifier, session || e.started_at || kind]), issue: e.issue_identifier,
          title: e.title || e.state || ({ running: "Running issue", blocked: "Blocked issue", retrying: "Queued for retry" })[kind],
          session, kind, report, started: timestamp(e.started_at), blockedAt: timestamp(e.blocked_at),
          activity: e.last_message || e.error || "", event: e.last_event || "",
          at: timestamp(e.last_event_at) ?? timestamp(e.blocked_at), turns: e.turn_count
        });
      }
    }
    return { runs, counts: { running: raw.running.length, blocked: raw.blocked.length, retrying: raw.retrying.length },
      totals: raw.codex_totals, at: timestamp(raw.generated_at) ?? Date.now(), notice: raw.factory_notice || "" };
  }

  function runtimeEvents(run) {
    const events = [];
    if (run.at && (run.activity || run.event)) {
      events.push({ key: JSON.stringify([run.key, run.at, run.event, run.activity]), run: run.key, issue: run.issue, agent: null,
        kind: "Runtime", at: run.at, title: (run.event || "Session update").replaceAll("_", " "), message: run.activity });
    }
    const r = run.report;
    if (r) events.push({ key: JSON.stringify([run.key, r.at, r.stage, r.agent, r.status, r.activity]), run: run.key, issue: run.issue,
      agent: r.agent, stage: r.stage, status: r.status, kind: r.status === "waiting" ? "Feedback" : "Agent report", at: r.at,
      title: agents[r.agent].name + " · " + FactoryUI.states[r.status], message: r.activity });
    return events;
  }

  return { frames, examples, answerFor, exampleRun, exampleEvents, exampleDays, exampleMetrics, runtimeState, runtimeEvents, compact, duration, timer };
})();
