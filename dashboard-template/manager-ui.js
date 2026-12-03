window.FactoryManagerUI = (() => {
  "use strict";
  const { action, badge, el, elementFrom, icon, option } = FactoryUI;

  function intakeButton(label, paused) {
    const button = action(label, paused ? "play" : "pause", "intake-button");
    button.dataset.state = paused ? "paused" : "open";
    return button;
  }

  function buttonExamples() {
    const panel = elementFrom(`<section class="panel settings-sample">
      <h3>Dashboard actions</h3>
      <div class="action-examples" data-dashboard></div>
      <h3>Form actions</h3>
      <div class="action-examples" data-form></div>
      <h3>Pending and disabled</h3>
      <div class="action-examples" data-states></div>
      <h3>Text and icon actions</h3>
      <div class="action-examples" data-actions></div>
      <h3>Intake</h3>
      <div class="action-examples" data-intake></div>
      <h3>Destructive actions</h3>
      <div class="issue-run"><div class="action-examples" data-destructive></div></div>
    </section>`);
    const settings = el("button", "icon-button");
    settings.type = "button";
    settings.setAttribute("aria-label", "Settings");
    settings.append(icon("settings", 17));
    panel.querySelector("[data-dashboard]").append(
      action("Add project", null, "button button-dashboard button-primary"),
      action("Open dashboard", "arrow", "button button-dashboard")
    );
    panel.querySelector("[data-form]").append(
      action("Save name", null, "button button-form button-primary"),
      action("Cancel", null, "button button-form")
    );
    panel.querySelector("[data-actions]").append(
      action("Manage Linear connections", null, "text-action"),
      settings
    );
    const pending = action("Saving name…", null, "button button-form button-primary");
    pending.disabled = true;
    pending.setAttribute("aria-busy", "true");
    const disabled = action("Validate", null, "button button-form");
    disabled.disabled = true;
    panel.querySelector("[data-states]").append(pending, disabled);
    panel.querySelector("[data-intake]").append(
      intakeButton("Pause intake", false),
      intakeButton("Resume intake", true)
    );
    for (const [label, paused] of [["Pausing…", false], ["Resuming…", true]]) {
      const intake = intakeButton(label, paused);
      intake.disabled = true;
      intake.setAttribute("aria-busy", "true");
      panel.querySelector("[data-intake]").append(intake);
    }
    panel.querySelector("[data-destructive]").append(
      action("Stop current run", null, "button issue-stop"),
      action("Confirm stop", null, "button issue-stop-confirm")
    );
    return panel;
  }

  const sections = ["projects", "connections", "telegram"];

  function workspace(embedded) {
    return elementFrom(`<div class="manager">
      ${embedded ? "" : `<header class="manager-header">
        <div class="manager-current" aria-live="polite">
          <span class="meta">Active project</span>
          <strong id="manager-active-name">Checking the runtime…</strong>
          <p id="manager-active-detail" class="meta"></p>
        </div>
        <a id="manager-dashboard" class="button button-dashboard manager-link" hidden>Open dashboard</a>
      </header>`}
      <div class="manager-feedback">
        <p id="manager-status" class="settings-readout feedback-ready" role="status" hidden></p>
        <p id="manager-error" class="notice" role="alert" hidden></p>
        <button id="manager-refresh" type="button" class="button" hidden>Refresh status</button>
      </div>
      <section id="manager-transition" class="panel settings-sample manager-transition" aria-labelledby="manager-transition-title" hidden>
        <h2 id="manager-transition-title">Project switch</h2>
        <div class="settings-readout" role="status">
          <strong id="manager-transition-heading"></strong>
          <p id="manager-transition-detail"></p>
          <p id="manager-transition-work" class="meta" hidden></p>
        </div>
        <button id="manager-cancel-switch" type="button" class="text-action" hidden>Cancel switch</button>
      </section>

      <div class="${embedded ? "manager-panels" : "settings-workspace"}">
        ${embedded ? "" : `<aside class="settings-rail">
          <nav aria-label="Settings">
            <a id="manager-projects-tab" class="settings-tab" href="?tab=projects">Projects</a>
            <a id="manager-connections-tab" class="settings-tab" href="?tab=connections">Connections</a>
            <a id="manager-telegram-tab" class="settings-tab" href="?tab=telegram">Telegram</a>
          </nav>
        </aside>`}
        <div class="settings-panels manager-panels">
          <div id="manager-projects" class="manager-panels">
            <section class="panel settings-sample" aria-labelledby="manager-projects-title">
              <div class="manager-panel-head">
                <h2 id="manager-projects-title">Projects</h2>
                <button id="manager-add" type="button" class="button button-dashboard button-primary">Add project</button>
              </div>
              <div id="manager-profile-list"></div>
            </section>
            <form id="manager-editor" class="panel settings-sample manager-editor" aria-labelledby="manager-editor-title" hidden>
              <h2 id="manager-editor-title" tabindex="-1">Add project</h2>
              <section class="manager-step" aria-labelledby="manager-repository-title">
                <h3 id="manager-repository-title">Repository</h3>
                <label for="manager-path">Local repository path</label>
                <div class="manager-control-row">
                  <input id="manager-path" spellcheck="false" autocomplete="off" placeholder="/Users/you/dev/project" aria-describedby="manager-repo-error">
                  <button id="manager-inspect" type="button" class="button button-form">Inspect</button>
                </div>
                <p id="manager-repo-error" class="notice" role="alert" hidden></p>
                <div id="manager-repo-details" class="manager-step-details" hidden>
                  <div class="settings-readout feedback-ready">
                    <strong id="manager-repo-status" role="status"></strong>
                    <dl class="manager-facts">
                      <dt>Origin</dt><dd id="manager-origin"></dd>
                      <dt>Base branch</dt><dd id="manager-base"></dd>
                    </dl>
                  </div>
                  <label>Project name<input id="manager-project-name" autocomplete="off"></label>
                  <div id="manager-ignore" class="settings-readout" hidden>
                    <p>These Git ignore rules are needed for worktrees and private project files.</p>
                    <ul id="manager-ignore-rules" class="mono"></ul>
                    <label class="manager-check"><input id="manager-repair" type="checkbox"> Add these rules when I save</label>
                  </div>
                </div>
              </section>
              <section class="manager-step" aria-labelledby="manager-linear-title">
                <h3 id="manager-linear-title">Linear</h3>
                <div id="manager-linear-fields" class="manager-step-details" hidden>
                  <div class="manager-field">
                    <label for="manager-connection">Linear connection</label>
                    <select id="manager-connection" aria-describedby="manager-linear-error"></select>
                  </div>
                  <a id="manager-add-connection" class="text-action" href="?tab=connections">Manage Linear connections</a>
                  <label for="manager-linear-project">Linear project URL or slug</label>
                  <div class="manager-control-row">
                    <input id="manager-linear-project" spellcheck="false" autocomplete="off" aria-describedby="manager-linear-error manager-linear-missing">
                    <button id="manager-validate" type="button" class="button button-form">Validate</button>
                  </div>
                  <p id="manager-linear-error" class="notice" role="alert" hidden></p>
                  <div id="manager-linear-result" class="settings-readout" hidden>
                    <strong id="manager-linear-name" role="status"></strong>
                    <p id="manager-linear-slug" class="mono"></p>
                    <a id="manager-linear-link" class="text-action" target="_blank" rel="noopener noreferrer" hidden>Open in Linear</a>
                    <dl class="manager-facts"><dt>Workflow states</dt><dd id="manager-linear-states"></dd></dl>
                    <p id="manager-linear-missing" role="alert" hidden></p>
                  </div>
                </div>
                <p id="manager-linear-hint" class="meta">Inspect a repository to continue.</p>
              </section>
              <section class="manager-step" aria-labelledby="manager-save-title">
                <h3 id="manager-save-title">Review and save</h3>
                <div id="manager-review-fields" class="manager-step-details" hidden>
                  <label class="manager-check"><input id="manager-promote" type="checkbox"> Promote eligible Backlog issues</label>
                  <details class="manager-options">
                    <summary>Delivery settings</summary>
                    <div class="manager-step-details">
                      <label>Workflow<input id="manager-workflow" autocomplete="off" spellcheck="false"></label>
                      <div class="manager-field">
                        <label for="manager-owner">Intake owner</label>
                        <select id="manager-owner"><option value="symphony">Symphony</option><option value="external">External controller</option></select>
                      </div>
                      <div class="manager-field">
                        <label for="manager-completion">Completion</label>
                        <select id="manager-completion"><option value="working-tree">Verified worktree changes</option><option value="merge">Merge a verified pull request</option></select>
                      </div>
                      <div id="manager-verification-field" class="manager-field" hidden>
                        <label for="manager-verification">Verification steps (JSON)</label>
                        <textarea id="manager-verification" rows="5" spellcheck="false" aria-describedby="manager-verification-hint manager-editor-error"></textarea>
                        <small id="manager-verification-hint" class="meta">Use a QA step with a command and its arguments, such as <code>make test</code>. GitHub must be available for merge.</small>
                      </div>
                    </div>
                  </details>
                </div>
                <p id="manager-review-status" class="meta" role="status">Inspect the repository and validate the Linear project before saving.</p>
                <p id="manager-editor-error" class="notice" role="alert" hidden></p>
                <div class="manager-actions">
                  <button id="manager-save" type="submit" class="button button-form button-primary">Save project</button>
                  <button id="manager-cancel-edit" type="button" class="button button-form">Cancel</button>
                </div>
              </section>
            </form>
          </div>

          <div id="manager-connections" class="manager-panels" hidden>
            <form id="manager-connection-form" class="panel settings-sample" aria-labelledby="manager-connections-title">
              <h2 id="manager-connections-title">Linear connections</h2>
              <p class="meta">Reuse a saved connection across projects.</p>
              <ul id="manager-connection-list" class="manager-connection-list"></ul>
              <h3 id="manager-connection-title">Add connection</h3>
              <label>Connection name<input id="manager-connection-name" required autocomplete="off" aria-describedby="manager-connection-error"></label>
              <label id="manager-key-field">Linear API key<input id="manager-key" type="password" required autocomplete="off" aria-describedby="manager-connection-error"></label>
              <p id="manager-connection-error" class="notice" role="alert" hidden></p>
              <p id="manager-connection-status" class="settings-readout feedback-ready" role="status" hidden></p>
              <div class="manager-actions">
                <button id="manager-save-connection" type="submit" class="button button-form button-primary">Save connection</button>
                <button id="manager-cancel-connection" type="button" class="button button-form" hidden>Cancel</button>
              </div>
            </form>
          </div>
          <div id="manager-telegram" class="manager-panels" hidden>
            <form id="manager-telegram-form" class="panel settings-sample" aria-labelledby="manager-telegram-title">
              <h2 id="manager-telegram-title">Telegram</h2>
              <p class="meta">The paired bot is shared by all projects.</p>
              <p id="manager-telegram-status" class="settings-readout" role="status"></p>
              <details id="manager-telegram-help" class="manager-options">
                <summary>First-time setup</summary>
                <ol class="manager-step-details manager-telegram-steps">
                  <li>If a project is active, pause intake and let its work finish. Stop the manager with <kbd>Ctrl+C</kbd> in its terminal before starting the project as a standalone Symphony profile.</li>
                  <li>In the standalone dashboard, open <strong>Settings → Telegram</strong>, connect a dedicated bot, and finish pairing in the private chat. Stop the standalone project once the dashboard shows <strong>Connected</strong>.</li>
                  <li>
                    <p>Enroll the project’s private pairing file with your shared receiver.</p>
                    <code class="mono manager-telegram-command">python3 -B integrations/tools/telegram_receiver.py enroll /absolute/path/to/telegram.json</code>
                    <p>Use the actual absolute path. The default file is <code>~/.local/state/software-factory/projects/&lt;profile-id&gt;/.symphony/telegram.json</code>.</p>
                    <p>If the receiver is new, install it from the same folder.</p>
                    <code class="mono manager-telegram-command">python3 -B integrations/tools/telegram_receiver.py install</code>
                  </li>
                  <li>Start the manager again. Save the same profile in <strong>Projects</strong> if needed. In <strong>Settings → Telegram</strong>, select that profile under <strong>Existing pairing</strong> and choose <strong>Reuse pairing</strong>.</li>
                </ol>
              </details>
              <div class="manager-field">
                <label for="manager-telegram-profile">Existing pairing</label>
                <select id="manager-telegram-profile" aria-describedby="manager-telegram-error"></select>
              </div>
              <p id="manager-telegram-when" class="meta" hidden>Changes take effect the next time you activate a project.</p>
              <p id="manager-telegram-error" class="notice" role="alert" hidden></p>
              <button id="manager-reuse-telegram" type="submit" class="button button-form button-primary">Reuse pairing</button>
            </form>
          </div>
        </div>
      </div>
    </div>`);
  }

  function safeUrl(value, type) {
    if (typeof value !== "string") return null;
    try {
      const url = new URL(value);
      if (url.username || url.password) return null;
      if (type === "dashboard") return url.protocol === "http:" && url.hostname === "127.0.0.1" && url.port ? url : null;
      return url.origin === "https://linear.app" ? url : null;
    } catch {
      return null;
    }
  }

  function ownerName(owner) {
    return { symphony: "Symphony", external: "External controller" }[owner] || "";
  }

  function phaseLabel(phase) {
    if (!phase) return "";
    const label = phase.replace(/[_-]/g, " ");
    return label[0].toUpperCase() + label.slice(1);
  }

  function mount(root, { read, send, tab: firstTab, onTab, onState, embedded = false } = {}) {
    const view = workspace(embedded);
    const $ = name => view.querySelector("#manager-" + name);
    const tabLink = id => embedded ? document.getElementById("settings-tab-" + id) : $(id + "-tab");
    if (embedded) {
      for (const id of sections) {
        $(id).setAttribute("role", "tabpanel");
        $(id).setAttribute("aria-labelledby", "settings-tab-" + id);
      }
    } else {
      $("projects-tab").prepend(icon("layers", 16));
      $("connections-tab").prepend(icon("log", 16));
      $("telegram-tab").prepend(icon("handoff", 16));
      $("dashboard").prepend(icon("arrow", 15));
    }
    root.append(view);

    const controls = {};
    for (const name of ["inspect", "validate", "save", "save-connection", "reuse-telegram", "cancel-switch"]) {
      controls[name] = $(name).textContent;
    }
    const waiting = {
      inspect: "Inspecting…", validate: "Validating…", save: "Saving project…",
      "save-connection": "Saving connection…", "reuse-telegram": "Checking pairing…", "cancel-switch": "Cancelling…"
    };
    let state, online = false, loading = true, busy = "", refreshing = false, generation = 0;
    let inspection, validation, editing, opener, draftVersion = 0;
    let tab, listKey, connectionKey, connectionEdit;

    function writeText(node, value) {
      if (node.textContent !== value) node.textContent = value;
    }

    function feedback(name, value = "") {
      const node = $(name);
      writeText(node, value);
      node.hidden = !value;
    }

    function settingsTab(next) {
      if (!embedded && !sections.includes(next)) next = "projects";
      if (next === tab) return;
      if (tab === "connections") $("key").value = "";
      tab = next;
      for (const id of sections) {
        $(id).hidden = id !== next;
        if (!embedded) {
          if (id === next) tabLink(id).setAttribute("aria-current", "page");
          else tabLink(id).removeAttribute("aria-current");
        }
      }
    }

    function setLink(node, href) {
      node.hidden = !href;
      if (href) node.href = href;
      else node.removeAttribute("href");
    }

    function setButton(name, unavailable, label = controls[name], pendingLabel = waiting[name]) {
      const node = $(name);
      const pending = busy === name;
      node.disabled = !!(unavailable || busy);
      if (pending) node.setAttribute("aria-busy", "true");
      else node.removeAttribute("aria-busy");
      writeText(node, pending ? pendingLabel : label);
    }

    function snapshotChanged() {
      if (!editing || !inspection) return false;
      const saved = state?.profiles.find(profile => profile.id === editing.id);
      return JSON.stringify(saved) !== JSON.stringify(editing);
    }

    function updateRuntime() {
      const active = state?.active, transition = state?.transition;
      const project = id => state?.profiles.find(profile => profile.id === id)?.name || id;
      if (!embedded) {
        const name = active ? active.name || project(active.project)
          : state ? "No active project" : loading ? "Checking the runtime…" : "Runtime unavailable";
        writeText($("active-name"), name);
        const detail = active
          ? [ownerName(active.owner), active.available ? (active.intake === "paused" ? "Intake paused" : "Intake enabled")
            : "Runtime unavailable", !online && "Last confirmed state"].filter(Boolean).join(" · ")
          : online ? "Activate a saved project to open its dashboard." : state ? "Last confirmed state" : "";
        writeText($("active-detail"), detail);
        setLink($("dashboard"), online && active?.available ? safeUrl(active.dashboard, "dashboard") : null);
      }
      $("transition").hidden = !transition;
      if (transition) {
        writeText($("transition-heading"),
          [project(transition.project), ownerName(transition.owner)].filter(Boolean).join(" · "));
        const description = transition.message || phaseLabel(transition.phase) || "Waiting for confirmation.";
        writeText($("transition-detail"), description);
        const work = [transition.issue, phaseLabel(transition.work_phase)].filter(Boolean).join(" · ");
        feedback("transition-work", work);
      }
      $("cancel-switch").hidden = !transition?.can_cancel;
      setButton("cancel-switch", !online);
      $("refresh").disabled = !!(busy || refreshing);
    }

    function updateProfiles() {
      const profiles = state?.profiles || [];
      const active = state?.active;
      const key = JSON.stringify([online, loading, profiles, active?.project, active?.owner, active?.available, state?.transition?.id]);
      const list = $("profile-list");
      if (key !== listKey) {
        const focused = list.contains(document.activeElement) ? document.activeElement.dataset.managerAction : null;
        if (profiles.length) {
          const items = profiles.map(profile => {
            const row = el("div", "manager-profile");
            const info = el("div", "manager-profile-info");
            const isActive = profile.id === active?.project;
            info.append(el("h3", "", profile.name),
              el("p", "meta", [ownerName(profile.intake_owner), profile.linear_name || profile.linear_project].filter(Boolean).join(" · ")),
              el("p", "meta mono", profile.repository));
            if (isActive) info.append(badge(active.available ? "complete" : "waiting", active.available ? "Active" : "Runtime unavailable"));
            if (profile.promote_backlog === null) info.append(badge("waiting", "Review the project’s workflow settings"));
            const actions = el("div", "manager-actions");
            const edit = action("Edit");
            edit.dataset.managerAction = "edit:" + profile.id;
            edit.onclick = () => openEditor(edit, profile);
            const activate = action(isActive && active.available ? "Apply saved settings" : "Activate");
            activate.dataset.managerAction = "activate:" + profile.id;
            activate.onclick = () => operate("activate", "activate", { project: profile.id }, "error");
            actions.append(edit, activate);
            row.append(info, actions);
            return row;
          });
          list.replaceChildren(...items);
        } else {
          const empty = state ? "No saved projects." : loading ? "Checking for saved projects…" : "Saved projects are unavailable.";
          list.replaceChildren(el("p", "meta", empty));
        }
        if (focused) [...list.querySelectorAll("button")].find(node => node.dataset.managerAction === focused)?.focus();
        listKey = key;
      }
      for (const node of list.querySelectorAll("button")) {
        const activation = node.dataset.managerAction.startsWith("activate:");
        node.disabled = !online || !!busy || (activation && !!state?.transition);
      }
      $("add").disabled = !online || !!busy;
    }

    function replaceOptions(node, placeholder, items, selected = node.value) {
      node.replaceChildren(option("", placeholder), ...items.map(item => option(item.id, item.name)));
      node.value = items.some(item => item.id === selected) ? selected : "";
    }

    function updateConnections() {
      const connections = state?.connections || [], profiles = state?.profiles || [];
      const key = JSON.stringify([connections, profiles, state?.telegram?.profile]);
      if (key !== connectionKey) {
        $("connection-list").replaceChildren(...(connections.length
          ? connections.map(connection => {
              const row = el("li", "manager-profile");
              const edit = action("Edit", null, "button button-form");
              edit.dataset.connectionId = connection.id;
              edit.setAttribute("aria-label", "Edit connection " + connection.name);
              edit.onclick = () => editConnection(connection);
              row.append(el("span", "manager-profile-info", connection.name), edit);
              return row;
            })
          : [el("li", "meta", "No saved Linear connections.")]));
        const prior = $("connection").value;
        replaceOptions($("connection"), "Select a connection", connections);
        if (prior && !$("connection").value) clearValidation();
        replaceOptions($("telegram-profile"), "Select a saved project", profiles,
          $("telegram-profile").value || state?.telegram?.profile);
        connectionKey = key;
      }
      const telegram = state?.telegram;
      const selected = telegram?.configured === true;
      const confirmed = online && typeof telegram?.available === "boolean";
      const available = selected && confirmed && telegram.available;
      let pairingStatus = state ? "No shared pairing selected." : loading ? "Checking the pairing…" : "Pairing status unavailable.";
      if (selected) {
        const fallback = available ? "Using an enrolled private chat." : "Shared pairing saved. Receiver availability is unconfirmed.";
        pairingStatus = confirmed ? telegram.message || fallback : fallback;
      }
      writeText($("telegram-status"), pairingStatus);
      $("telegram-status").classList.toggle("feedback-ready", available);
      $("telegram-when").hidden = !state?.active;
      const editingName = !!connectionEdit;
      writeText($("connection-title"), editingName ? "Edit connection name" : "Add connection");
      $("key-field").hidden = editingName;
      $("connection-name").disabled = busy === "save-connection";
      $("key").disabled = editingName || busy === "save-connection";
      $("cancel-connection").hidden = !editingName;
      $("cancel-connection").disabled = !!busy;
      for (const button of $("connection-list").querySelectorAll("button")) button.disabled = !online || !!busy;
      if (editingName) setButton("save-connection", !online, "Save name", "Saving name…");
      else setButton("save-connection", !online);
      setButton("reuse-telegram", !online || !!state?.transition || !$("telegram-profile").value);
    }

    function editConnection(connection) {
      const previous = connectionEdit;
      connectionEdit = connection;
      $("connection-name").value = connection?.name || "";
      $("key").value = "";
      feedback("connection-status");
      feedback("connection-error");
      updateConnections();
      if (connection) {
        $("connection-name").focus();
        $("connection-name").select();
      } else if (previous) {
        queueMicrotask(() => $("connection-list").querySelector(`[data-connection-id="${CSS.escape(previous.id)}"]`)?.focus());
      }
    }

    function updateEditor() {
      const exists = !!inspection;
      for (const name of ["repo-details", "linear-fields", "review-fields"]) $(name).hidden = !exists;
      $("linear-hint").hidden = exists;
      $("verification-field").hidden = $("completion").value !== "merge";
      const changed = snapshotChanged();
      const needsRepair = !!inspection?.missing_ignore.length && !$("repair").checked;
      const status = changed ? "The saved profile changed. Inspect again to review the latest settings."
        : !exists ? "Inspect the repository and validate the Linear project before saving."
        : !validation?.valid ? "Validate the current Linear and delivery settings before saving."
        : needsRepair ? "Approve the required ignore rules before saving."
        : "Repository and Linear checked. You can save this project.";
      writeText($("review-status"), status);
      for (const field of $("editor").querySelectorAll("input, select, textarea")) field.disabled = busy === "save";
      $("cancel-edit").disabled = !!busy;
      setButton("inspect", !online || !$("path").value.trim());
      setButton("validate", !online || !exists || changed || !$("connection").value || !$("linear-project").value.trim());
      setButton("save", !online || !exists || changed || needsRepair || !validation?.valid || !$("project-name").value.trim());
    }

    function render() {
      updateRuntime();
      updateProfiles();
      updateConnections();
      updateEditor();
    }

    function clearValidation() {
      validation = null;
      $("linear-result").hidden = true;
      $("linear-project").removeAttribute("aria-invalid");
      $("connection").removeAttribute("aria-invalid");
      feedback("linear-error");
    }

    function showInspection(result) {
      inspection = result;
      const profile = result.draft;
      $("path").value = profile.repository;
      $("project-name").value = profile.name;
      $("origin").textContent = profile.origin;
      $("base").textContent = profile.base_branch;
      $("repo-status").textContent = result.workflow_error || (result.workflow_exists ? "Existing workflow settings found." : "Repository ready for setup.");
      $("repo-status").parentElement.classList.toggle("feedback-ready", !result.workflow_error);
      $("ignore-rules").replaceChildren(...result.missing_ignore.map(rule => el("li", "", rule)));
      $("ignore").hidden = !result.missing_ignore.length;
      $("repair").checked = false;
      $("connection").value = profile.connection_id || (state.connections.length === 1 ? state.connections[0].id : "");
      $("linear-project").value = profile.linear_project || "";
      $("linear-project").readOnly = !!profile.linear_id;
      $("workflow").value = profile.workflow || "software-factory-v1.md";
      $("owner").value = profile.intake_owner || "symphony";
      $("promote").checked = !!profile.promote_backlog;
      $("completion").value = profile.delivery_policy?.completion || "working-tree";
      $("verification").value = profile.automatic_verification ? JSON.stringify(profile.automatic_verification, null, 2) : "";
      $("verification").placeholder = JSON.stringify({ stage: "qa", steps: [{ label: "Tests", kind: "check", argv: ["make", "test"] }] });
    }

    function showValidation(result) {
      validation = result;
      $("linear-name").textContent = result.name;
      $("linear-slug").textContent = result.slug;
      $("linear-states").textContent = result.states.join(", ") || "None";
      const missing = result.missing_states.join(", ");
      setLink($("linear-link"), safeUrl(result.url, "linear"));
      feedback("linear-missing", missing ? "Missing required states: " + missing + "." : "");
      $("linear-result").classList.toggle("feedback-ready", result.valid);
      $("linear-result").hidden = false;
      if (!result.valid) $("linear-project").setAttribute("aria-invalid", "true");
    }

    function currentDraft() {
      const completion = $("completion").value;
      const profile = {
        ...inspection.draft,
        connection_id: $("connection").value,
        linear_project: $("linear-project").value.trim(),
        intake_owner: $("owner").value,
        name: $("project-name").value.trim(),
        workflow: $("workflow").value.trim(),
        promote_backlog: $("promote").checked,
        delivery_policy: { ...inspection.draft.delivery_policy, completion }
      };
      if (completion === "merge") {
        try {
          profile.automatic_verification = JSON.parse($("verification").value);
        } catch {
          throw new Error("Enter the verification steps in the JSON format shown in Delivery settings.");
        }
        if (!Array.isArray(profile.automatic_verification?.steps) ||
          !profile.automatic_verification.steps.some(step => step?.kind === "check" && step.argv?.length)) {
          throw new Error("Add at least one verification check with a command.");
        }
      }
      return profile;
    }

    async function refresh() {
      if (refreshing || busy) return;
      const before = generation;
      refreshing = true;
      try {
        const latest = await read();
        if (generation !== before) return;
        state = latest;
        online = true;
        $("refresh").hidden = true;
        if (root.isConnected) onState?.(state);
      } catch {
        if (generation !== before) return;
        online = false;
        $("refresh").hidden = false;
      } finally {
        refreshing = false;
        if (generation === before) {
          loading = false;
          if (!online) feedback("error", state ? "The manager is unavailable. Showing the last confirmed state." : "The manager is unavailable.");
          else if ($("error").textContent.startsWith("The manager is unavailable")) feedback("error");
          render();
        }
      }
    }

    async function operate(operation, route, payload, errorSlot, onSuccess) {
      if (!state || !online || busy) return;
      const before = draftVersion;
      const guarded = !["inspect", "validate"].includes(route);
      busy = operation;
      ++generation;
      feedback("status");
      feedback("error");
      feedback(errorSlot);
      render();
      let readBack = false;
      try {
        const result = await send(route, guarded ? { revision: state.revision, ...payload } : payload, state.csrf);
        if (result.state) {
          state = result.state;
          $("refresh").hidden = true;
          if (root.isConnected) onState?.(state, route);
        }
        if (guarded || draftVersion === before) onSuccess?.(result);
      } catch (error) {
        if (error.state) state = error.state;
        if (error.unconfirmed || ["stale_revision", "foreign_origin", "inactive_project", "stale_switch", "switch_in_progress"].includes(error.code)) {
          online = false;
          $("refresh").hidden = false;
          readBack = true;
        }
        const detail = error.unconfirmed && guarded ? " The request outcome is unconfirmed. Review current status before trying again." : "";
        if (guarded || draftVersion === before) {
          feedback(errorSlot, error.message + detail);
          if (!error.unconfirmed && operation === "inspect") $("path").setAttribute("aria-invalid", "true");
          if (!error.unconfirmed && operation === "validate") $("linear-project").setAttribute("aria-invalid", "true");
        }
      } finally {
        busy = "";
        render();
        if (readBack) void refresh();
      }
    }

    function inspectRepository() {
      inspection = null;
      clearValidation();
      feedback("editor-error");
      $("path").removeAttribute("aria-invalid");
      return operate("inspect", "inspect", { repository: $("path").value.trim() }, "repo-error", result => {
        showInspection(result.inspection);
        editing = state.profiles.find(profile => profile.id === result.inspection.draft.id);
        $("path").readOnly = !!editing;
        if (editing) writeText($("editor-title"), "Edit " + editing.name);
      });
    }

    function openEditor(trigger, profile) {
      opener = trigger;
      editing = profile;
      inspection = null;
      ++draftVersion;
      clearValidation();
      feedback("repo-error");
      feedback("editor-error");
      $("path").removeAttribute("aria-invalid");
      $("path").value = profile?.repository || "";
      $("path").readOnly = !!profile;
      $("editor-title").textContent = profile ? "Edit " + profile.name : "Add project";
      $("editor").hidden = false;
      $("editor-title").focus();
      if (profile) void inspectRepository();
      else updateEditor();
    }

    function closeEditor(focusTarget = opener) {
      $("editor").hidden = true;
      inspection = null;
      editing = null;
      ++draftVersion;
      clearValidation();
      queueMicrotask(() => {
        const target = focusTarget?.isConnected ? focusTarget : $("add");
        (target.disabled ? tabLink("projects") : target)?.focus();
      });
    }

    function selectTab(id, event) {
      if (event.ctrlKey || event.metaKey || event.altKey || event.shiftKey) return;
      event.preventDefault();
      if (!embedded) settingsTab(id);
      onTab?.(id);
      tabLink(id)?.focus();
    }
    if (!embedded) for (const id of sections) tabLink(id).onclick = event => selectTab(id, event);
    $("add-connection").onclick = event => selectTab("connections", event);
    $("refresh").onclick = refresh;
    $("add").onclick = event => openEditor(event.currentTarget);
    $("cancel-edit").onclick = () => closeEditor();
    $("path").oninput = () => {
      inspection = null;
      ++draftVersion;
      clearValidation();
      feedback("repo-error");
      feedback("editor-error");
      $("path").removeAttribute("aria-invalid");
      updateEditor();
    };
    $("inspect").onclick = inspectRepository;
    for (const [field, control] of [["path", "inspect"], ["linear-project", "validate"]]) {
      $(field).onkeydown = event => {
        if (event.key !== "Enter" || event.isComposing) return;
        event.preventDefault();
        $(control).click();
      };
    }
    for (const name of ["connection", "linear-project", "owner", "project-name", "workflow", "promote", "completion", "verification"]) {
      $(name).oninput = () => {
        ++draftVersion;
        clearValidation();
        feedback("editor-error");
        $("verification").removeAttribute("aria-invalid");
        updateEditor();
      };
    }
    $("repair").onchange = updateEditor;
    $("validate").onclick = () => {
      clearValidation();
      let profile;
      try {
        profile = currentDraft();
      } catch (error) {
        feedback("editor-error", error.message);
        $("verification").setAttribute("aria-invalid", "true");
        $("verification").focus();
        return;
      }
      void operate("validate", "validate", { profile }, "linear-error", result => showValidation(result.validation));
    };
    $("editor").onsubmit = event => {
      event.preventDefault();
      if ($("save").disabled) return;
      const profile = { ...currentDraft(), validation: validation.validation };
      void operate("save", "save", { profile, repair_ignore: $("repair").checked }, "editor-error", () => {
        feedback("status", profile.name + " saved. Activate it from Projects when you’re ready.");
        closeEditor($("add"));
      });
    };
    $("cancel-connection").onclick = () => editConnection(null);
    $("connection-form").onsubmit = event => {
      event.preventDefault();
      if ($("save-connection").disabled) return;
      const name = $("connection-name").value.trim(), key = $("key").value;
      $("key").value = "";
      feedback("connection-status");
      const route = connectionEdit ? "rename-connection" : "connections";
      const payload = connectionEdit ? { name, connection_id: connectionEdit.id, previous_name: connectionEdit.name } : { name, key };
      void operate("save-connection", route, payload, "connection-error", () => {
        editConnection(null);
        feedback("connection-status", name + " saved.");
      });
    };
    $("telegram-profile").onchange = updateConnections;
    $("telegram-form").onsubmit = event => {
      event.preventDefault();
      if ($("reuse-telegram").disabled) return;
      void operate("reuse-telegram", "telegram", { profile: $("telegram-profile").value }, "telegram-error");
    };
    $("cancel-switch").onclick = () => {
      void operate("cancel-switch", "cancel", { id: state.transition.id }, "error");
    };
    settingsTab(firstTab);
    render();
    void refresh();
    return { refresh, settingsTab };
  }

  return { buttonExamples, mount, safeUrl };
})();
