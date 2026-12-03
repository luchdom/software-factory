window.FactoryUI = (() => {
  const { agents } = window.FactoryWorkflow;
  const states = {
    working: "Working", waiting: "Waiting for feedback", idle: "Idle",
    complete: "Complete", stopped: "Stopped", unknown: "Unreported"
  };
  const portraitColors = {
    blue: "#2468f5", peach: "#fc672c", rose: "#e64772", sand: "#f2b311",
    violet: "#7953e9", teal: "#039974", slate: "#4277ae"
  };

  function el(tag, className, text) {
    const element = document.createElement(tag);
    if (className) element.className = className;
    if (text !== undefined) element.textContent = text;
    return element;
  }

  const paths = {
    overview: "M3 3h7v8H3z M14 3h7v5h-7z M14 12h7v9h-7z M3 15h7v6H3z",
    agents: "M8 5v-2m8 2v-2 M6 6h12l2 2v9l-2 2H6l-2-2V8z M8 11v2m8-2v2m-6 3h4 M2 10v4m20-4v4",
    person: "M16 7a4 4 0 1 1-8 0 4 4 0 1 1 8 0 M4 21v-2a8 6 0 0 1 16 0v2",
    analytics: "M3 3v17h18 M7 15v-4m5 4V6m5 9V9",
    activity: "M2 12h5l3-7 4 14 3-7h5",
    branch: "M5 5v12a3 3 0 1 0 3 3 M5 13c0-4 10-1 11-7 M13 5a3 3 0 1 0 6 0a3 3 0 1 0-6 0 M2 4a3 3 0 1 0 6 0a3 3 0 1 0-6 0",
    project: "M3 9h18l-2-5H5z M5 10v10h14V10 M9 20v-5h5v5 M8 5l-1 4m5-4v4m4-4 1 4",
    layers: "M3 8l9-5 9 5-9 5z M3 12l9 5 9-5m-18 4 9 5 9-5",
    clock: "M21 12a9 9 0 1 1-18 0a9 9 0 1 1 18 0 M12 7v6l4 2",
    check: "M5 12l4 4L19 6",
    checkCircle: "M21 12a9 9 0 1 1-18 0a9 9 0 1 1 18 0 M8 12l3 3 5-6",
    token: "M4 7l8-4 8 4-8 4z M4 7v10l8 4 8-4V7 M12 11v10",
    pause: "M8 5v14m8-14v14",
    play: "M7 4l12 8-12 8z",
    next: "M5 5l10 7-10 7z M19 5v14",
    prev: "M19 5L9 12l10 7z M5 5v14",
    replay: "M3 10a9 9 0 1 1 1 7 M3 4v6h6",
    down: "M6 9l6 6 6-6",
    right: "M9 6l6 6-6 6",
    arrow: "M4 12h16m-6-6 6 6-6 6",
    close: "M5 5l14 14m0-14L5 19",
    search: "M16 10a6 6 0 1 1-12 0a6 6 0 1 1 12 0 M15 15l6 6",
    inspect: "M8 3H3v5m13-5h5v5M3 16v5h5m13-5v5h-5 M15 12a3 3 0 1 1-6 0a3 3 0 1 1 6 0",
    signal: "M4 19v-3m5 3v-7m5 7V8m5 11V4",
    log: "M8 5h13M8 12h13M8 19h13 M3 5h.2M3 12h.2M3 19h.2",
    calendar: "M4 5h16v15H4z M4 10h16 M8 3v4m8-4v4",
    handoff: "M3 7h15l-4-4m4 4-4 4 M21 17H6l4 4m-4-4 4-4",
    lock: "M5 10h14v11H5z M8 10V7a4 4 0 0 1 8 0v3",
    server: "M3 4h18v7H3z M3 14h18v7H3z M6 7h1m-1 10h1",
    flag: "M5 21V3m0 1c5-4 8 4 14 0v9c-6 4-9-4-14 0",
    arrowUp: "M5 17 18 4m-8 0h8v8",
    book: "M3 5c4-1 6 0 9 2 3-2 5-3 9-2v14c-4-1-6 0-9 2-3-2-5-3-9-2z M12 7v14",
    table: "M3 4h18v16H3z M3 9h18 M9 9v11",
    sort: "M7 4v15m-4-4 4 4 4-4 M17 20V5m-4 4 4-4 4 4",
    left: "M15 6l-6 6 6 6",
    info: "M21 12a9 9 0 1 1-18 0a9 9 0 1 1 18 0 M12 11v6m0-10v.3",
    swatches: "M3 4h6v15a3 3 0 0 1-6 0z M9 10l4-4 5 5-9 9 M14 16h7v6H6",
    settings: "M9.2 2h5.6l.4 2.3 1.6.9 2.2-.8 2.8 4.9-1.8 1.5v1.9l1.8 1.5-2.8 4.9-2.2-.8-1.6.9-.4 2.3H9.2l-.4-2.3-1.6-.9-2.2.8-2.8-4.9L4 12.7v-1.9L2.2 9.3 5 4.4l2.2.8 1.6-.9z M15.5 12a3.5 3.5 0 1 1-7 0a3.5 3.5 0 1 1 7 0"
  };

  const glyphs = new Map();
  function icon(name, size = 18) {
    const key = name + "/" + size;
    if (glyphs.has(key)) return glyphs.get(key).cloneNode();
    const node = el("canvas", "icon");
    const scale = Math.max(2, window.devicePixelRatio || 1);
    node.width = node.height = Math.round(size * scale);
    node.style.width = node.style.height = size + "px";
    node.setAttribute("aria-hidden", "true");
    const pen = node.getContext("2d");
    pen.scale(node.width / 24, node.height / 24);
    pen.lineWidth = 1.65;
    pen.lineCap = pen.lineJoin = "round";
    pen.stroke(new Path2D(paths[name]));
    // A CSS mask keeps the strokes in sync with the control's text color.
    const mask = el("span", "glyph");
    mask.style.setProperty("--glyph", "url(" + node.toDataURL() + ")");
    mask.style.width = mask.style.height = size + "px";
    mask.setAttribute("aria-hidden", "true");
    glyphs.set(key, mask);
    return mask;
  }

  function avatar(id, size = 40) {
    const tile = el("span", "avatar");
    tile.style.setProperty("--portrait-color", portraitColors[agents[id].color]);
    tile.style.setProperty("--avatar-size", size + "px");
    tile.setAttribute("aria-hidden", "true");
    tile.append(el("span", "portrait"));
    return tile;
  }

  function badge(state, label = states[state]) {
    return el("span", "status status-" + state, label);
  }

  function station(stage, state, selected = false, idleLabel = "Upcoming") {
    const node = el("button", "station is-" + state);
    node.type = "button";
    node.dataset.stage = stage.id;
    node.setAttribute("aria-pressed", String(selected));
    const ordinal = window.FactoryWorkflow.stages.indexOf(stage) + 1;
    const status = { waiting: "Waiting", working: "In progress", idle: idleLabel }[state] || states[state];
    node.setAttribute("aria-label", "Step " + ordinal + ", " + stage.name + ", " + status);
    const number = el("span", "step-number", String(ordinal).padStart(2, "0"));
    number.setAttribute("aria-hidden", "true");
    const copy = el("span", "station-copy");
    copy.append(el("strong", "station-name", stage.name), badge(state, status));
    node.append(number, copy);
    return node;
  }

  function action(label, glyph, className = "button") {
    const button = el("button", className);
    button.type = "button";
    if (glyph) button.append(icon(glyph, 16));
    button.append(el("span", "", label));
    return button;
  }

  const sparkColors = { green: "#07875c", blue: "#2c5aef", amber: "#e66c22", violet: "#8240df" };
  function spark(values, tone) {
    const canvas = el("canvas", "spark");
    canvas.width = 136; canvas.height = 52;
    canvas.setAttribute("aria-hidden", "true");
    const pen = canvas.getContext("2d");
    const low = Math.min(...values), high = Math.max(...values);
    const points = values.map((n, i) => [3 + 130 * i / Math.max(1, values.length - 1), 45 - 33 * (n - low) / (high - low || 1)]);
    pen.beginPath();
    points.forEach(([x, y], i) => i ? pen.lineTo(x, y) : pen.moveTo(x, y));
    pen.strokeStyle = sparkColors[tone]; pen.lineWidth = 3; pen.lineJoin = "round"; pen.stroke();
    pen.lineTo(133, 52); pen.lineTo(3, 52); pen.closePath();
    pen.globalAlpha = .09; pen.fillStyle = sparkColors[tone]; pen.fill();
    return canvas;
  }

  function metric(item) {
    const cell = el("div", "metric");
    const label = el("div", "metric-label");
    label.append(icon(item.icon, 15), el("span", "", item.label));
    const value = el("div", "metric-value");
    value.append(el("strong", "", item.value));
    if (item.series?.length > 1) value.append(spark(item.series, item.tone));
    cell.append(label, value, el("span", "metric-note", item.note));
    return cell;
  }

  function hydrate(root) {
    for (const slot of root.querySelectorAll("[data-icon]")) {
      slot.replaceWith(icon(slot.dataset.icon, Number(slot.dataset.size || 18)));
    }
    return root;
  }

  // Only authored HTML goes through this helper. Runtime text is inserted with el().
  function elementFrom(markup) {
    const template = document.createElement("template");
    template.innerHTML = markup.trim();
    const element = template.content.firstElementChild;
    return hydrate(element);
  }

  function option(value, label) {
    const item = el("option", "", label);
    item.value = value;
    return item;
  }

  function pair(list, label, value, className = "") {
    list.append(el("dt", "", label), el("dd", className, value));
  }

  return { el, icon, iconNames: Object.keys(paths), avatar, badge, station, action, metric, states,
    hydrate, elementFrom, option, pair };
})();
