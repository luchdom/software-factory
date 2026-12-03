/* Issue details use the same modal and focus management as the other inspectors. */
window.FactoryIssueDrawer = (() => {
  "use strict";
  const { el, icon, avatar, badge, action, option, pair } = FactoryUI;
  const { agents } = FactoryWorkflow;
  const dateFormat = new Intl.DateTimeFormat(undefined, { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });

  function time(value) {
    const date = new Date(value);
    if (!value || Number.isNaN(date.getTime())) return el("span", "muted", "Time unreported");
    const node = el("time", "", dateFormat.format(date));
    node.dateTime = date.toISOString();
    node.title = date.toLocaleString(undefined, { dateStyle: "full", timeStyle: "long" });
    return node;
  }

  function markedStatus(label) {
    const tones = {
      "in progress": "working", running: "working", done: "complete", completed: "complete",
      passed: "complete", "in review": "waiting", held: "waiting", stopped: "waiting", stale: "waiting",
      blocked: "waiting", "on hold": "waiting", "waiting for input": "waiting", "waiting for feedback": "waiting",
      failed: "negative"
    };
    const pill = el("span", "status-pill issue-pill");
    pill.append(badge(tones[String(label).toLowerCase()] || "idle", label || "Unreported"));
    return pill;
  }

  function agentName(id, size) {
    const agent = agents[id];
    const person = el("span", "issue-person");
    if (agent) person.append(avatar(id, size));
    person.append(el("span", "", agent?.name || "Unreported"));
    return person;
  }

  function field(list, name, content) {
    pair(list, name, "");
    list.lastElementChild.append(content);
  }

  function disclosure(key, label, glyph, meta, content) {
    const details = el("details", "issue-disclosure");
    details.dataset.section = key;
    const summary = el("summary"), arrow = el("span", "issue-chevron");
    summary.append(icon(glyph, 16), el("span", "issue-disclosure-name", label));
    if (meta) summary.append(el("small", "issue-disclosure-meta", meta));
    arrow.append(icon("down", 14));
    summary.append(arrow);
    const body = el("div", "issue-disclosure-body");
    body.append(content);
    details.append(summary, body);
    return details;
  }

  function linearUrl(value) {
    if (!value) return null;
    try {
      const url = new URL(value);
      return url.protocol === "https:" && url.hostname === "linear.app" && !url.username && !url.password ? url.href : null;
    } catch { return null; }
  }

  function identity(issue) {
    const head = el("header", "issue-identity"), line = el("div", "issue-kicker");
    line.append(el("span", "issue-key mono", issue.id), markedStatus(issue.state));
    if (issue.held) line.append(markedStatus("On hold"));
    if (issue.priority) {
      const label = /priority/i.test(issue.priority) ? issue.priority : issue.priority + " priority";
      line.append(el("span", "issue-priority", label));
    }
    if (issue.sample) line.append(el("small", "issue-record-source", "Sample record"));
    const facts = el("dl", "issue-facts");
    const milestone = el("span", "issue-milestone");
    milestone.append(el("span", "", issue.milestone?.name || "No milestone"));
    if (issue.milestone?.target) milestone.append(el("small", "", "Due " + issue.milestone.target));
    field(facts, "Milestone", milestone);
    field(facts, "Assigned agent", agentName(issue.agentId, 26));
    head.append(line, el("h3", "issue-title", issue.title), facts);
    const href = linearUrl(issue.url);
    if (href) {
      const link = el("a", "issue-source", "Open in Linear");
      link.href = href; link.target = "_blank"; link.rel = "noopener noreferrer";
      link.append(icon("arrowUp", 13));
      head.append(link);
    }
    return head;
  }

  function checkpoint(value) {
    const section = el("section", "issue-checkpoint");
    const heading = el("div", "issue-section-head");
    heading.append(icon("flag", 16), el("h4", "", "Saved checkpoint"));
    section.append(heading);
    if (!value) {
      section.append(el("p", "issue-empty", "No checkpoint saved for this issue."));
      return section;
    }
    section.append(el("p", "issue-checkpoint-summary", value.summary));
    if (value.next) {
      const next = el("div", "issue-next");
      next.append(el("strong", "", "Next action"), el("p", "", value.next));
      section.append(next);
    }
    if (value.detail) section.append(disclosure("checkpoint", "Checkpoint details", "inspect", "", el("p", "issue-note", value.detail)));
    return section;
  }

  function runPanel(run, requestStop) {
    const finished = run && ["Stopped", "Completed", "Failed"].includes(run.status);
    const section = el("section", "issue-run"), head = el("div", "issue-section-head");
    const title = el("h4", "issue-run-title", finished ? "Last run" : "Current run");
    head.append(icon("activity", 17), title);
    if (run) head.append(markedStatus(run.status));
    section.append(head);
    if (!run) {
      section.append(el("p", "issue-empty", "No active run for this issue."));
      return section;
    }
    section.append(el("p", "issue-run-event", run.event || "No event captured."));
    const meta = el("div", "issue-run-meta");
    if (run.agentId || run.actor === "operator") {
      meta.append(el("span", "issue-stamp", "Reported by"), run.agentId ? agentName(run.agentId, 27) : el("span", "", "You"));
    }
    if (run.at) {
      const stamp = el("span", "issue-stamp", "Last event ");
      stamp.append(time(run.at));
      meta.append(stamp);
    }
    section.append(meta);
    if (run.id) {
      const session = el("p", "issue-session-id", "Session ");
      session.append(el("code", "", run.id));
      section.append(session);
    }
    if (requestStop && !finished) {
      const controls = el("div", "issue-run-controls");
      const stop = action("Stop current run", null, "button issue-stop");
      stop.onclick = () => {
        const confirmation = el("div", "issue-confirm");
        const question = el("strong", "", "Stop this example run?");
        question.id = "issue-stop-question";
        confirmation.setAttribute("role", "group");
        confirmation.setAttribute("aria-labelledby", question.id);
        const reason = el("p", "", "This pauses intake and places the issue on hold. Its checkpoint and saved work stay available.");
        reason.id = "issue-stop-effect";
        const buttons = el("div", "issue-confirm-actions");
        const cancel = action("Cancel", null), confirm = action("Confirm stop", null, "button issue-stop-confirm");
        confirm.setAttribute("aria-describedby", reason.id);
        cancel.onclick = () => { controls.replaceChildren(stop); stop.focus(); };
        confirm.onclick = requestStop;
        buttons.append(cancel, confirm);
        confirmation.append(question, reason, buttons);
        controls.replaceChildren(confirmation);
        cancel.focus();
      };
      controls.append(stop);
      section.append(controls);
    }
    return section;
  }

  function historyBody(runs, previous) {
    if (!runs.length) return el("p", "issue-empty", "No saved runs for this issue.");
    const body = el("div", "issue-history");
    const picker = el("div", "issue-run-picker"), label = el("label", "", "Saved run"), select = el("select");
    select.id = "issue-saved-run";
    label.htmlFor = select.id;
    for (const run of runs) select.append(option(run.id, run.id + " · " + run.outcome));
    if (runs.some(run => run.id === previous)) select.value = previous;
    picker.append(label, select);
    const entry = el("div", "issue-history-entry");
    function render() {
      const run = runs.find(item => item.id === select.value);
      const dates = el("dl", "issue-facts issue-history-facts");
      field(dates, "Outcome", markedStatus(run.outcome));
      field(dates, "Started", time(run.started));
      field(dates, "Ended", time(run.ended));
      entry.replaceChildren(el("p", "issue-history-summary", run.summary), dates);
      const events = [...(run.events || [])].sort((a, b) => new Date(b.at) - new Date(a.at));
      if (!events.length) { entry.append(el("p", "issue-empty", "No events captured for this run.")); return; }
      const list = el("ol", "issue-timeline");
      list.setAttribute("aria-label", "Session events, newest first");
      for (const event of events) {
        const row = el("li");
        row.append(time(event.at), el("p", "", event.text));
        list.append(row);
      }
      entry.append(list);
    }
    select.onchange = render;
    render();
    body.append(picker, entry);
    return body;
  }

  function dependenciesBody(items) {
    if (!items.length) return el("p", "issue-empty", "No issue dependencies recorded.");
    const list = el("ul", "issue-records");
    for (const item of items) {
      const row = el("li"), label = el("div", "issue-record-meta");
      const href = linearUrl(item.url);
      const identifier = el(href ? "a" : "span", "mono", item.id);
      if (href) {
        identifier.href = href; identifier.target = "_blank"; identifier.rel = "noopener noreferrer";
        identifier.setAttribute("aria-label", "Open " + item.id + " in Linear");
        identifier.append(icon("arrowUp", 12));
      }
      label.append(el("span", "", item.relation), identifier, markedStatus(item.state));
      row.append(label, el("p", "", item.title));
      list.append(row);
    }
    return list;
  }

  function outputDetails(key, label, text, description) {
    const pre = el("pre", "issue-output", text);
    pre.tabIndex = 0;
    pre.setAttribute("role", "region");
    pre.setAttribute("aria-label", description || label);
    const details = disclosure(key, label, "log", "", pre);
    details.classList.add("issue-artifact");
    if (description) details.querySelector("summary").setAttribute("aria-label", label + " for " + description);
    return details;
  }

  function verificationBody(result) {
    if (!result) return el("p", "issue-empty", "No host E2E result recorded.");
    const body = el("div"), facts = el("dl", "issue-facts");
    field(facts, "Result", markedStatus(result.outcome));
    if (result.at) field(facts, "Checked", time(result.at));
    if (result.revision) field(facts, "Revision", el("code", "", result.revision));
    body.append(el("p", "issue-note", result.summary), facts);
    if (result.output) body.append(outputDetails("verification-output", "Verification output", result.output));
    return body;
  }

  function changesBody(changes) {
    if (!changes.length) return el("p", "issue-empty", "No saved changes for this issue.");
    const list = el("ul", "issue-records");
    for (const change of changes) {
      const row = el("li");
      row.append(el("code", "", change.path), el("p", "", change.summary));
      if (change.patch) row.append(outputDetails("patch-" + change.path, "View patch", change.patch, change.path));
      list.append(row);
    }
    return list;
  }

  function open(initial, trigger, { onStop } = {}) {
    let issue = initial;
    const sheet = el("article", "issue-sheet"), notice = el("p", "issue-result");
    notice.setAttribute("role", "status");
    notice.tabIndex = -1;

    function stop() {
      const updated = onStop();
      if (!updated) {
        render();
        notice.textContent = "This run has changed. Reopen the issue to see its current state.";
        notice.focus();
        return;
      }
      issue = updated;
      render();
      notice.textContent = "Example run stopped. Intake is paused and the issue is on hold.";
      notice.focus();
    }

    function render() {
      const expanded = new Set([...sheet.querySelectorAll("details[open]")].map(item => item.dataset.section));
      const previousRun = sheet.querySelector(".issue-run-picker select")?.value;
      const history = issue.history || [], dependencies = issue.dependencies || [], changes = issue.changes || [];
      const evidence = el("div", "issue-evidence");
      evidence.append(
        disclosure("history", "Session history", "clock", history.length + (history.length === 1 ? " saved run" : " saved runs"), historyBody(history, previousRun)),
        disclosure("deps", "Dependencies", "branch", String(dependencies.length), dependenciesBody(dependencies)),
        disclosure("e2e", "Host E2E", "checkCircle", issue.verification?.outcome || "No result", verificationBody(issue.verification)),
        disclosure("instruction", "Saved instruction", "log", "", el("p", issue.instruction ? "issue-note" : "issue-empty", issue.instruction || "No instruction saved.")),
        disclosure("changes", "Saved changes", "layers", String(changes.length), changesBody(changes)),
        disclosure("workpad", "Workpad", "book", "", el("p", issue.workpad ? "issue-note" : "issue-empty", issue.workpad || "No workpad saved."))
      );
      sheet.replaceChildren(identity(issue), checkpoint(issue.checkpoint), runPanel(issue.run, onStop ? stop : null), notice, evidence);
      for (const item of sheet.querySelectorAll("details")) item.open = expanded.has(item.dataset.section);
    }

    render();
    const dialog = FactoryPatterns.openDialog("Issue details", [sheet], trigger);
    dialog.querySelector("#dialog-body").scrollTop = 0;
    return dialog;
  }

  return { open };
})();
