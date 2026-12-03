window.FactoryPatterns = (() => {
  "use strict";
  const { agents, stages } = FactoryWorkflow;
  const { el, icon, avatar, pair, elementFrom } = FactoryUI;
  const data = FactoryData;
  const dayName = new Intl.DateTimeFormat("en", { weekday: "short" });
  const shortDate = new Intl.DateTimeFormat("en", { month: "short", day: "numeric" });
  const localTime = new Intl.DateTimeFormat(undefined, { hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false });
  function asciiTime(ms) { return ms === null || ms === undefined ? "—" : localTime.format(ms); }

  function runtimeStrip() {
    return elementFrom(`
      <div class="runtime-strip" aria-label="Current runtime">
        <span><i class="dot-running"></i><b id="running-count">—</b> running</span>
        <span><i class="dot-waiting"></i><b id="waiting-count">—</b> waiting</span>
        <span class="elapsed" title="Selected session elapsed time"><i data-icon="clock" data-size="14"></i><span class="sr-only">Elapsed time </span><b id="elapsed" class="mono">—</b></span>
        <button type="button" id="on-duty" class="on-duty" hidden></button>
      </div>
    `);
  }
  function scopeControls() {
    return elementFrom(`
      <div class="view-controls">
        <label class="source-select"><i data-icon="signal" data-size="15"></i><span class="sr-only">Data source</span>
          <select id="source"><option value="demo">Example replay</option><option value="live">Local runtime</option></select><i data-icon="down" data-size="12"></i>
        </label>
        <label class="range-select" id="range-field"><i data-icon="calendar" data-size="15"></i><span class="sr-only">Analytics period</span>
          <select id="range"><option value="7">Last 7 days</option><option value="14">Last 14 days</option></select><i data-icon="down" data-size="12"></i>
        </label>
        <span id="live-period" class="meta" hidden>Runtime totals</span>
      </div>
    `);
  }
  function updateRuntime(strip, run, counts) {
    strip.querySelector("#running-count").textContent = counts?.running ?? "—";
    strip.querySelector("#waiting-count").textContent = counts?.blocked ?? "—";
    const duty = strip.querySelector("#on-duty");
    duty.hidden = !run || run.kind === "stopped";
    if (run) {
      const id = run.requests?.at(-1)?.to || run.report?.agent;
      const owner = id === "operator";
      const name = owner ? "Your input" : id ? agents[id].name : run.issue;
      const label = owner ? "Review your input request for " + run.issue : "Inspect " + run.issue + (id ? " · " + name : "");
      duty.title = label; duty.setAttribute("aria-label", label);
      if (duty.dataset.label !== label) {
        duty.replaceChildren(owner ? icon("person", 16) : id ? avatar(id, 33) : icon("signal", 16), el("span", "duty-name", name));
        duty.dataset.label = label;
      }
    }
  }

  function legend(label, fill) {
    const key = el("span", "legend-key"); key.append(el("i", "swatch " + fill), el("span", "", label)); return key;
  }
  function exampleBuckets(days) {
    return days.map(d => ({ ...d, label: days.length > 7 ? String(new Date(d.at).getDate()) : dayName.format(d.at), name: shortDate.format(d.at) }));
  }
  function chart(buckets) {
    const box = el("div"), keys = el("div", "chart-legend");
    keys.append(legend("Input tokens", "input-fill"), legend("Output tokens", "output-fill")); box.append(keys);
    if (!buckets.length) {
      box.append(el("p", "empty", "Token changes appear after two runtime snapshots.")); return box;
    }
    const high = Math.max(2, ...buckets.map(b => b.input + b.output));
    const magnitude = 10 ** Math.floor(Math.log10(high)), rounded = Math.ceil(high / magnitude / .5) * magnitude * .5;
    const plot = el("div", "plot" + (buckets.length > 8 ? " dense" : ""));
    const axis = el("div", "axis"); axis.setAttribute("aria-hidden", "true");
    [rounded, rounded / 2, 0].forEach(n => axis.append(el("span", "", data.compact(n))));
    const cols = el("div", "plot-columns"); cols.style.setProperty("--columns", buckets.length);
    for (const [i, b] of buckets.entries()) {
      const cell = el("div", "plot-cell"); cell.tabIndex = 0; cell.dataset.bucket = String(i);
      const description = b.name + " · " + b.input.toLocaleString() + " input, " + b.output.toLocaleString() + " output";
      cell.setAttribute("role", "img"); cell.setAttribute("aria-label", description);
      const stack = el("div", "bar-track");
      for (const type of ["input", "output"]) {
        const bar = el("i", "bar " + type + "-fill"); bar.style.height = (100 * b[type] / rounded) + "%"; stack.append(bar);
      }
      cell.append(stack, el("span", "x-label", b.label), el("span", "chart-tooltip", description)); cols.append(cell);
    }
    plot.append(axis, cols); box.append(plot); return box;
  }
  function eventRow(event, full) {
    const row = el("div", "event-row");
    if (event.agent) row.append(avatar(event.agent, full ? 40 : 32));
    else { const mark = el("span", "project-icon"); mark.append(icon(event.actor === "operator" ? "person" : "activity", 15)); row.append(mark); }
    const words = el("div", "event-text");
    words.append(el("strong", "", event.title));
    if (full && event.message) words.append(el("p", "", event.message));
    words.append(el("small", "", [event.agent ? agents[event.agent].name : event.actor === "operator" ? "You" : event.issue, event.kind].join(" · ")));
    const time = el("time", "event-time", asciiTime(event.at));
    time.dateTime = new Date(event.at).toISOString(); time.title = new Date(event.at).toLocaleString();
    row.append(words, time); return row;
  }
  function outcomeRow(label, value, fill) {
    const row = el("div", "outcome-row"); row.append(legend(label, fill), el("strong", "", value)); return row;
  }
  function table(headers, rows) {
    const t = el("table"), head = el("thead"), first = el("tr"), body = el("tbody");
    for (const name of headers) { const th = el("th", "", name); th.scope = "col"; first.append(th); }
    head.append(first);
    for (const values of rows) { const row = el("tr"); values.forEach(v => row.append(el("td", "", v))); body.append(row); }
    t.append(head, body); return t;
  }
  function outcomes(splits) {
    const total = splits.reduce((n, s) => n + (s[1] || 0), 0), bar = el("div", "outcome-bar");
    for (const [, count, fill] of splits) { const part = el("i", fill); part.style.width = (total ? count * 100 / total : 0) + "%"; bar.append(part); }
    return [bar, ...splits.map(([label, n, fill]) => outcomeRow(label, String(n ?? "—"), fill))];
  }
  function exampleBreakdown(days) {
    const runs = days.flatMap(d => d.runs), ok = runs.filter(r => r.ok).length;
    return {
      count: runs.length,
      splits: [["Completed", ok, "success-fill"], ["Failed", runs.length - ok, "failure-fill"]],
      headers: ["Date", "Completed", "Failed", "Median runtime", "Input tokens", "Output tokens"],
      rows: [...days].reverse().map(d => [shortDate.format(d.at), d.runs.filter(r => r.ok).length, d.runs.filter(r => !r.ok).length,
        data.exampleMetrics([d])[2].value, d.input.toLocaleString(), d.output.toLocaleString()])
    };
  }

  let dialog, opener;
  function openDialog(title, body, trigger) {
    if (!dialog) {
      dialog = elementFrom(`
      <dialog id="details" aria-labelledby="dialog-title"><div class="dialog-head"><h2 id="dialog-title"></h2>
        <button type="button" id="close-dialog" class="icon-button" aria-label="Close details"><i data-icon="close" data-size="16"></i></button></div>
        <div id="dialog-body"></div></dialog>
    `);
      document.body.append(dialog);
      dialog.querySelector("#close-dialog").onclick = () => dialog.close();
      dialog.addEventListener("close", () => {
        let target = opener;
        if (target?.id && !target.isConnected) target = document.getElementById(target.id) || target;
        if (target && !target.isConnected) {
          for (const key of ["agent", "eventKey"]) {
            if (target.dataset[key]) target = [...document.querySelectorAll("[data-agent], [data-event-key]")].find(n => n.dataset[key] === target.dataset[key]) || target;
          }
        }
        if (target?.isConnected) target.focus({ preventScroll: true });
      });
    }
    opener = trigger;
    dialog.querySelector("#dialog-title").textContent = title;
    dialog.querySelector("#dialog-body").replaceChildren(...body);
    dialog.showModal();
    dialog.querySelector("#close-dialog").focus();
    return dialog;
  }
  function profile(id, opener, model = { source: "demo", run: data.exampleRun(3), events: data.exampleEvents(3) }) {
    const a = agents[id], list = el("dl", "profile-meta");
    pair(list, "Specialty", a.group);
    pair(list, "Participates in", stages.filter(s => s.team.includes(id)).map(s => s.name).join(", "));
    pair(list, "Produces", a.output);
    const stageId = model.run?.report?.agent === id ? model.run.report.stage :
      model.events.find(e => e.run === model.run?.key && e.agent === id && e.stage)?.stage;
    const stage = stages.find(s => s.id === stageId) || stages.find(s => s.team.includes(id));
    const tabs = el("div", "trace-tabs"), content = el("div", "profile-content");
    tabs.setAttribute("role", "group"); tabs.setAttribute("aria-label", "Agent details");
    for (const [key, label] of [["summary","Definition"], ["log","Activity log"], ["plan","Plan"]]) {
      const button = el("button", "", label);
      button.type = "button";
      button.setAttribute("aria-pressed", String(key === "summary"));
      button.onclick = () => {
        for (const item of tabs.children) item.setAttribute("aria-pressed", String(item === button));
        if (key === "summary") content.replaceChildren(el("p", "", a.definition), list);
        else content.replaceChildren(FactoryWorkspace.trace(key, id, stage, model));
      };
      tabs.append(button);
    }
    content.append(el("p", "", a.definition), list);
    openDialog(a.name, [avatar(id, 82), tabs, content], opener);
  }
  function drawDirectory(grid, count, search, model) {
    const query = search.trim().toLocaleLowerCase();
    const filtered = Object.entries(agents).filter(([,a]) => [a.name,a.group,a.definition].join(" ").toLocaleLowerCase().includes(query));
    count.textContent = filtered.length + " of " + Object.keys(agents).length + " agents";
    const cards = filtered.map(([id, a]) => {
      const card = el("button", "panel agent-card"); card.type = "button"; card.dataset.agent = id; card.setAttribute("aria-haspopup", "dialog");
      const identity = el("span", "agent-id"), name = el("span");
      name.append(el("strong", "", a.name), el("small", "", a.group)); identity.append(avatar(id,53), name);
      const foot = el("span", "card-foot"); foot.append(el("span", "", "View definition"), icon("arrow", 14));
      card.append(identity, el("p", "", a.definition), foot); card.onclick = () => profile(id, card, model); return card;
    });
    grid.replaceChildren(...(cards.length ? cards : [el("p", "empty", "No agents match this search.")]));
  }

  function workflowDefinition(trigger) {
    const list = el("ol", "definition-list");
    for (const s of stages) { const item = el("li"); item.append(el("strong", "", s.name), el("span", "", s.team.map(id => agents[id].name).join(" · "))); list.append(item); }
    const source = el("details", "definition-source");
    source.append(el("summary", "", "View definition as JSON"), el("pre", "", JSON.stringify({ stages, agents }, null, 2)));
    openDialog("Example delivery workflow", [el("p", "", "The template reads the ordered stages and their agent roles from workflow.js."), list, source], trigger);
  }
  function agentStatus(id, { run, source, snapshot }) {
    if (run?.kind === "stopped") return { state: "idle" };
    const outgoing = run?.requests?.find(request => request.from === id);
    const incoming = run?.requests?.find(request => request.to === id);
    if (outgoing) {
      const target = outgoing.to === "operator" ? "you" : agents[outgoing.to].name;
      return { state: "waiting", label: "Waiting on " + target, outgoing, incoming };
    }
    if (incoming) return { state: "working", label: "Preparing reply", incoming };
    if (run?.report?.agent === id) return { state: run.report.status };
    return { state: source === "demo" || (snapshot && !run) ? "idle" : "unknown" };
  }

  function reviewRequest(run, request, trigger, onAnswer) {
    const origin = el("div", "request-origin");
    origin.append(avatar(request.from, 32), el("strong", "", agents[request.from].name), el("span", "issue-tag", run.issue));
    const content = [origin, el("p", "request-context", request.context)];
    const receipt = run.receipt?.request.id === request.id ? run.receipt.answer : null;
    const title = request.question;
    if (receipt) {
      const saved = el("div", "decision-saved");
      saved.append(icon("checkCircle", 19), el("strong", "", (request.inputLabel ? "You answered “" : "You chose “") + receipt.label + "”"), el("p", "", receipt.description));
      openDialog(title, [...content, saved], trigger);
    } else if (request.inputLabel && onAnswer) {
      const form = el("form", "written-answer"), field = el("label", "", request.inputLabel), input = el("textarea");
      input.rows = 2; input.required = true; field.append(input);
      const submit = el("button", "request-action", "Send answer"); submit.type = "submit"; submit.disabled = true;
      form.append(field, submit);
      const dialog = openDialog(title, [...content, form], trigger);
      input.oninput = () => { submit.disabled = !input.value.trim(); };
      form.onsubmit = event => {
        event.preventDefault();
        if (onAnswer(run.key, request.id, { text: input.value })) dialog.close();
      };
      input.focus();
    } else if (request.options && onAnswer) {
      const options = el("div", "decision-options");
      options.setAttribute("role", "group"); options.setAttribute("aria-label", "Choose your answer");
      const hint = el("p", "decision-hint", "Select an option to record your answer in this example.");
      const dialog = openDialog(title, [...content, hint, options], trigger);
      for (const choice of request.options) {
        const button = el("button", "decision-option");
        button.type = "button"; button.dataset.choice = choice.id;
        const copy = el("span", "choice-copy"), line = el("span", "choice-label");
        line.append(el("strong", "", choice.label));
        if (choice.id === request.recommended) line.append(el("span", "recommended", "Recommended"));
        copy.append(line, el("span", "choice-description", choice.description));
        button.append(el("span", "choice-number", choice.id), copy);
        button.onclick = () => { if (onAnswer(run.key, request.id, choice.id)) dialog.close(); };
        options.append(button);
      }
    } else {
      const meta = el("dl", "profile-meta");
      pair(meta, "Reply expected from", request.to === "operator" ? "You" : agents[request.to].name);
      openDialog(title, [...content, meta], trigger);
    }
  }
  function noticeContent(message, control) {
    return control ? [el("span", "", message), control] : [el("span", "", message)];
  }

  return { runtimeStrip, updateRuntime, scopeControls, asciiTime, shortDate, chart, exampleBuckets,
    eventRow, outcomes, table, exampleBreakdown, profile, drawDirectory, openDialog, workflowDefinition, agentStatus, reviewRequest, noticeContent };
})();
