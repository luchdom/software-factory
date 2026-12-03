window.FactoryEventTable = (() => {
  "use strict";
  const { agents, stages } = FactoryWorkflow;
  const { el, icon, avatar, badge, option, pair, states, elementFrom } = FactoryUI;
  const { asciiTime, eventRow, openDialog } = FactoryPatterns;
  const pageSize = 6;

  function showEvent(event, opener) {
    const details = el("dl", "profile-meta");
    const stage = stages.find(s => s.id === event.stage);
    pair(details, "Issue", event.issue);
    if (event.actor === "operator") pair(details, "Answered by", "You");
    pair(details, "Event type", event.kind);
    if (stage) pair(details, "Stage", stage.name);
    pair(details, "Reported status", states[event.status] || states.unknown);
    pair(details, "Time", new Date(event.at).toLocaleString());
    const body = [];
    if (event.agent) {
      const who = el("div", "person-cell");
      who.append(avatar(event.agent, 48), el("strong", "", agents[event.agent].name));
      body.push(who);
    }
    if (event.message) body.push(el("p", "", event.message));
    openDialog(event.title, [...body, details], opener);
  }

  function record(event) {
    const row = el("tr");
    const identity = el("td", "record-agent"), who = el("div", "person-cell");
    const agent = agents[event.agent], label = el("div", "cell-lines");
    const human = event.actor === "operator";
    label.append(el("strong", "", agent?.name || (human ? "You" : "Runtime")), el("small", "", agent?.group || (human ? "Operator" : "Symphony")));
    if (agent) who.append(avatar(event.agent, 37));
    else { const mark = el("span", "project-icon"); mark.append(icon(human ? "person" : "server", 16)); who.append(mark); }
    who.append(label); identity.append(who);
    const subject = el("td", "record-subject"), name = el("div", "cell-lines");
    const stage = stages.find(s => s.id === event.stage);
    name.append(el("strong", "", event.title), el("small", "", [event.issue, stage?.name].filter(Boolean).join(" · ")));
    subject.append(name);
    const status = el("td", "status-pill"); status.append(badge(event.status || "unknown"));
    const time = el("time", "mono", asciiTime(event.at));
    time.dateTime = new Date(event.at).toISOString();
    time.title = new Date(event.at).toLocaleString();
    const timeCell = el("td"); timeCell.append(time);
    const actionCell = el("td", "row-action"), button = el("button", "icon-button row-open");
    button.type = "button"; button.title = "View event details";
    button.setAttribute("aria-label", "View details for " + event.title); button.setAttribute("aria-haspopup", "dialog");
    button.dataset.eventKey = event.key; button.append(icon("right", 15));
    button.onclick = () => showEvent(event, button);
    actionCell.append(button);
    row.append(identity, subject, el("td", "kind-cell", event.kind), status, timeCell, actionCell);
    return row;
  }

  function create({ initialView = "table" } = {}) {
    const element = elementFrom(`
      <section class="panel event-panel" aria-labelledby="events-title">
        <header class="panel-head ledger-head">
          <div class="ledger-title"><span class="section-symbol"><i data-icon="log" data-size="17"></i></span>
            <div><h2 id="events-title">Session events</h2><p id="log-scope"></p></div>
          </div>
          <div class="view-switch" aria-label="Event layout" role="group">
            <button type="button" data-layout="list"><i data-icon="log" data-size="14"></i>List</button>
            <button type="button" data-layout="table"><i data-icon="table" data-size="14"></i>Table</button>
          </div>
        </header>
        <div class="ledger-tools">
          <label class="search ledger-search"><i data-icon="search" data-size="15"></i><span class="sr-only">Search events</span><input type="search" placeholder="Search events"></label>
          <label class="filter-select"><span class="sr-only">Event type</span><select id="event-filter"><option value="all">All event types</option></select></label>
          <button type="button" class="mobile-time-sort"><i data-icon="sort" data-size="14"></i><span>Newest first</span></button>
        </div>
        <div class="table-wrap ledger-scroll" role="region" aria-label="Session event table" tabindex="0">
          <table class="record-table" aria-label="Session events">
            <thead><tr><th scope="col">Agent</th><th scope="col">Event</th><th scope="col">Type</th><th scope="col">Status</th>
              <th scope="col" aria-sort="descending"><button type="button" class="sort-time">Time <i data-icon="sort" data-size="13"></i></button></th>
              <th scope="col"><span class="sr-only">Details</span></th></tr></thead><tbody></tbody>
          </table>
        </div>
        <div id="event-log" class="event-log"></div>
        <div class="ledger-empty" hidden><i data-icon="search" data-size="23"></i><strong>No matching events</strong><p>Try another search or event type.</p>
          <button class="text-action" type="button">Clear filters</button></div>
        <footer class="ledger-foot"><span class="result-count" role="status"></span><nav class="pager" aria-label="Event pages"></nav></footer>
      </section>
    `);
    const find = selector => element.querySelector(selector);
    const search = find("input"), filter = find("#event-filter"), list = find("#event-log"), body = find("tbody");
    const pager = find(".pager"), count = find(".result-count"), scroll = find(".ledger-scroll"), empty = find(".ledger-empty");
    const sort = find(".sort-time"), mobileSort = find(".mobile-time-sort"), switches = element.querySelectorAll("[data-layout]");
    let items = [], page = 1, ascending = false, view = initialView;

    function pageButton(label, target, text, glyph, selected) {
      const button = el("button", selected ? "current" : "");
      button.type = "button"; button.setAttribute("aria-label", label);
      if (glyph) button.append(icon(glyph, 13));
      if (text) button.append(el("span", "", text));
      if (selected) { button.setAttribute("aria-current", "page"); }
      button.disabled = target < 1 || target > Math.ceil(filtered.length / pageSize);
      button.onclick = () => { page = target; draw(); pager.querySelector('[aria-current="page"]')?.focus({ preventScroll: true }); };
      return button;
    }

    let filtered = [];
    function draw() {
      const focusKey = document.activeElement?.dataset.eventKey;
      const query = search.value.trim().toLocaleLowerCase();
      filtered = items.filter(event => (filter.value === "all" || event.kind === filter.value) && (!query ||
        [event.title, event.issue, agents[event.agent]?.name, event.kind, states[event.status], event.message].join(" ").toLocaleLowerCase().includes(query)));
      if (view === "table") filtered.sort((a, b) => ascending ? a.at - b.at : b.at - a.at);
      for (const button of switches) button.setAttribute("aria-pressed", String(button.dataset.layout === view));
      const pages = Math.max(1, Math.ceil(filtered.length / pageSize));
      page = Math.min(page, pages);
      const start = (page - 1) * pageSize, slice = filtered.slice(start, start + pageSize);
      scroll.hidden = view !== "table" || !filtered.length;
      list.hidden = view !== "list" || !filtered.length;
      empty.hidden = Boolean(filtered.length);
      if (!filtered.length) {
        const hasFilters = Boolean(query || filter.value !== "all");
        empty.querySelector("strong").textContent = hasFilters ? "No matching events" : "No events yet";
        empty.querySelector("p").textContent = hasFilters ? "Try another search or event type." : "Session updates will appear here.";
        empty.querySelector("button").hidden = !hasFilters;
      }
      sort.parentElement.setAttribute("aria-sort", ascending ? "ascending" : "descending");
      sort.setAttribute("aria-label", ascending ? "Sort by time, newest first" : "Sort by time, oldest first");
      mobileSort.hidden = view !== "table";
      mobileSort.querySelector("span").textContent = ascending ? "Oldest first" : "Newest first";
      mobileSort.setAttribute("aria-label", ascending ? "Show newest events first" : "Show oldest events first");
      body.replaceChildren(...(view === "table" ? slice.map(record) : []));
      list.replaceChildren(...(view === "list" ? filtered.map(event => eventRow(event, true)) : []));
      count.textContent = !filtered.length ? "0 events" : view === "list" ? filtered.length + (filtered.length === 1 ? " event" : " events")
        : "Showing " + (start + 1) + "–" + (start + slice.length) + " of " + filtered.length + " events";
      pager.hidden = view !== "table" || !filtered.length;
      if (!pager.hidden) {
        const buttons = [pageButton("Previous page", page - 1, "", "left")];
        for (let i = 1; i <= pages; i++) {
          if (i === 1 || i === pages || Math.abs(i - page) <= 1) buttons.push(pageButton("Page " + i, i, String(i), null, i === page));
          else if (i === page - 2 || i === page + 2) buttons.push(el("span", "", "…"));
        }
        buttons.push(pageButton("Next page", page + 1, "", "right"));
        pager.replaceChildren(...buttons);
      }
      if (focusKey && !document.activeElement?.dataset.eventKey) {
        [...body.querySelectorAll("[data-event-key]")].find(node => node.dataset.eventKey === focusKey)?.focus({ preventScroll: true });
      }
    }
    function reset() { search.value = ""; filter.value = "all"; page = 1; ascending = false; draw(); }
    search.oninput = filter.onchange = () => { page = 1; draw(); };
    sort.onclick = mobileSort.onclick = () => { ascending = !ascending; page = 1; draw(); };
    for (const button of switches) button.onclick = () => { view = button.dataset.layout; page = 1; draw(); };
    empty.querySelector("button").onclick = () => { reset(); search.focus(); };
    function update(next, scope) {
      items = next;
      find("#log-scope").textContent = scope;
      const types = [...new Set(items.map(e => e.kind))].sort(), selected = filter.value;
      filter.replaceChildren(option("all", "All event types"), ...types.map(type => option(type, type)));
      filter.value = types.includes(selected) ? selected : "all";
      draw();
    }
    return { element, update, reset };
  }
  return { create };
})();
