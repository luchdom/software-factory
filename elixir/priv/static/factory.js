(() => {
  const fallbackDrafts = new Map();
  const draftPrefix = "symphony:owner-draft:";

  // The configured runtime has a new LiveView session after the setup process exits.
  async function reconnectConfiguredDashboard() {
    const setup = document.getElementById("factory-project-setup");
    if (!setup) return;
    try {
      if (document.visibilityState === "visible") {
        const response = await fetch("/api/v1/workflow-readiness", {cache: "no-store", redirect: "error"});
        if (response.ok) {
          const state = await response.json();
          if (state.ready && state.project === setup.dataset.setupProject) {
            window.location.reload();
            return;
          }
        }
      }
    } catch {
      // The port can be briefly unavailable while the host changes processes.
    }
    window.setTimeout(reconnectConfiguredDashboard, 2000);
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", reconnectConfiguredDashboard, {once: true});
  } else {
    reconnectConfiguredDashboard();
  }

  function withDraftStore(callback) {
    try {
      return callback(window.sessionStorage);
    } catch {
      return undefined;
    }
  }

  function draftKey(element) {
    const scope = document.querySelector("[data-owner-draft-scope]")?.dataset.ownerDraftScope;
    if (!scope || !element.dataset.draftFamily) return null;
    return draftPrefix + scope + ":" + element.dataset.draftFamily;
  }

  function deleteDraft(key) {
    if (!key) return;
    fallbackDrafts.delete(key);
    withDraftStore(storage => storage.removeItem(key));
  }

  function pruneDrafts(scope, eligible) {
    const prefix = draftPrefix + scope + ":";
    function obsolete(key, contents) {
      if (!scope || !key.startsWith(prefix)) return true;
      try {
        const record = JSON.parse(contents);
        const allowed = eligible[record.category];
        return allowed && allowed[key.slice(prefix.length)] !== record.revision;
      } catch {
        return true;
      }
    }
    for (const [key, value] of fallbackDrafts) {
      if (obsolete(key, value)) fallbackDrafts.delete(key);
    }
    withDraftStore(storage => {
      for (const key of Object.keys(storage)) {
        if (key.startsWith(draftPrefix) && obsolete(key, storage.getItem(key))) storage.removeItem(key);
      }
    });
  }

  function storeDraft(key, revision, category, answer) {
    if (!key || new TextEncoder().encode(answer).length > 8000) return;
    const value = JSON.stringify({revision, category, answer});
    fallbackDrafts.set(key, value);
    withDraftStore(storage => {
      const keys = Object.keys(storage).filter(item => item.startsWith(draftPrefix) && item !== key);
      if (keys.length >= 16) storage.removeItem(keys[0]);
      storage.setItem(key, value);
    });
    if (fallbackDrafts.size > 16) fallbackDrafts.delete(fallbackDrafts.keys().next().value);
  }

  function discardRecordedDraft(element) {
    const key = draftKey(element);
    if (!key) return;
    const value = withDraftStore(storage => storage.getItem(key)) || fallbackDrafts.get(key);
    try {
      if (value && JSON.parse(value).revision === element.dataset.draftRevision) deleteDraft(key);
    } catch {
      deleteDraft(key);
    }
  }

  function loadDraft(key, revision) {
    if (!key) return null;
    const value = withDraftStore(storage => storage.getItem(key)) || fallbackDrafts.get(key);
    if (!value) return null;
    try {
      const record = JSON.parse(value);
      if (record.revision === revision && typeof record.answer === "string") return record.answer;
    } catch {
      // Discard malformed or older entries.
    }
    deleteDraft(key);
    return null;
  }

  function restoreFocus(opener) {
    const target = opener?.isConnected && opener.matches("a[href], button, input, select, summary, [tabindex='0']") ?
      opener : document.getElementById("page-title");
    target?.focus({ preventScroll: true });
  }

  window.SymphonyFactoryHooks = {
    FactoryDialog: {
      mounted() {
        this.opener = document.activeElement;
        this.el.showModal();
        this.el.querySelector("[data-dialog-initial-focus]")?.focus();
        this.onCancel = event => {
          event.preventDefault();
          this.el.querySelector("[data-dialog-close]").click();
        };
        this.onKey = event => {
          if (event.key !== "Tab") return;
          const controls = this.el.querySelectorAll(
            "a[href], button:not(:disabled), input:not(:disabled):not([type=hidden]), textarea:not(:disabled), select:not(:disabled), summary, [tabindex='0']"
          );
          const visible = Array.from(controls).filter(control => {
            const closed = control.closest("details:not([open])");
            return control.getClientRects().length && (!closed || control === closed.querySelector("summary"));
          });
          if (!visible.length) return;
          const first = visible[0];
          const last = visible.at(-1);
          if (event.shiftKey && document.activeElement === first) {
            event.preventDefault();
            last.focus();
          } else if (!event.shiftKey && document.activeElement === last) {
            event.preventDefault();
            first.focus();
          }
        };
        this.el.addEventListener("cancel", this.onCancel);
        this.el.addEventListener("keydown", this.onKey);
      },
      beforeUpdate() {
        this.previousAction = this.el.contains(document.activeElement) ? document.activeElement : null;
      },
      updated() {
        if (this.previousAction && (!this.previousAction.isConnected || this.previousAction.disabled)) {
          const result = this.el.querySelector("[data-dialog-result]") || this.el.querySelector("[data-dialog-close]");
          result?.focus({ preventScroll: true });
        }
      },
      destroyed() {
        if (this.el.open) this.el.close();
        restoreFocus(this.opener);
      }
    },
    FactoryConnection: {
      mounted() {
        this.handleEvent("external-stop-expired", () => {
          requestAnimationFrame(() => {
            if (document.activeElement !== document.body) return;
            const target = document.getElementById("external-stop-trigger") ||
              document.getElementById("external-run-notice") || document.getElementById("page-title");
            target?.focus({ preventScroll: true });
          });
        });
      },
      disconnected() {
        this.el.hidden = false;
      },
      reconnected() {
        this.el.hidden = true;
      }
    },
    FactoryDraftScope: {
      mounted() { this.clean(); },
      updated() { this.clean(); },
      clean() {
        const eligible = JSON.parse(this.el.dataset.draftEligibility || "{}");
        pruneDrafts(this.el.dataset.ownerDraftScope, eligible);
      }
    },
    DiscardOwnerDraft: {
      mounted() { discardRecordedDraft(this.el); }
    },
    FactoryDraft: {
      mounted() {
        this.restore();
        this.el.addEventListener("input", () => {
          const selected = this.el.querySelector("textarea[name='answer'], input[name='answer']:checked");
          if (selected) {
            const {draftRevision, draftCategory} = this.el.dataset;
            storeDraft(draftKey(this.el), draftRevision, draftCategory, selected.value);
          }
          this.enableSave();
        });
      },
      updated() { this.restore(); },
      restore() {
        const answer = loadDraft(draftKey(this.el), this.el.dataset.draftRevision);
        if (answer !== null) {
          const written = this.el.querySelector("textarea[name='answer']");
          const option = Array.from(this.el.querySelectorAll("input[name='answer']")).find(input => input.value === answer);
          if (written && !written.value) {
            written.value = answer;
            this.syncRestored(answer);
          }
          if (option && !this.el.querySelector("input[name='answer']:checked")) {
            option.checked = true;
            this.syncRestored(answer);
          }
        }
        this.enableSave();
      },
      syncRestored(answer) {
        const request = this.el.elements.request?.value;
        if (!request || this.synced === answer) return;
        this.synced = answer;
        const scope = this.el.elements.scope?.value || "";
        this.pushEvent("request_draft", {request, scope, answer});
      },
      enableSave() {
        const submit = this.el.querySelector("button[type='submit']");
        const selected = this.el.querySelector("textarea[name='answer'], input[name='answer']:checked");
        if (!submit || this.el.classList.contains("phx-submit-loading")) return;
        const answer = selected?.value || "";
        submit.disabled = this.el.getAttribute("aria-busy") === "true" ||
          !answer.trim() || new TextEncoder().encode(answer).length > 8000;
      }
    },
    FactoryToken: {
      mounted() {
        this.el.addEventListener("submit", () => {
          window.setTimeout(() => {
            const token = this.el.querySelector("input[type='password']");
            if (token) token.value = "";
          }, 0);
        });
      }
    },
    FactoryDirectory: {
      mounted() { this.reveal(); },
      updated() { this.reveal(); },
      reveal() {
        const selected = this.el.dataset.selectedAgent;
        if (this.selected === selected) return;
        const previous = this.selected;
        this.selected = selected;
        if (selected) {
          const inspector = this.el.querySelector("#factory-inspector");
          inspector?.focus({ preventScroll: true });
          inspector?.scrollIntoView({ block: "nearest" });
        } else if (previous) {
          const card = Array.from(this.el.querySelectorAll("[data-agent-id]")).find(node => node.dataset.agentId === previous);
          restoreFocus(card);
          document.activeElement?.scrollIntoView({ block: "nearest" });
        }
      }
    },
    FactoryEventLayout: {
      mounted() {
        this.narrow = window.matchMedia("(max-width: 650px)");
        this.setLayout = () => {
          const layout = this.el.dataset.layout === "auto" ? (this.narrow.matches ? "list" : "table") : this.el.dataset.layout;
          for (const button of this.el.querySelectorAll("[phx-value-layout]")) {
            button.setAttribute("aria-pressed", String(button.getAttribute("phx-value-layout") === layout));
          }
        };
        this.setLayout();
        this.narrow.addEventListener("change", this.setLayout);
      },
      updated() { this.setLayout(); },
      destroyed() { this.narrow.removeEventListener("change", this.setLayout); }
    },
    FactoryManagedSettings: {
      mounted() {
        const { tab, origin, example } = this.el.dataset;
        this.el.replaceChildren();
        if (example) {
          this.manager = FactoryManagerUI.mount(this.el, {
            tab, read: async () => JSON.parse(example),
            send: async () => { throw new Error("Use Settings to edit a real project."); }
          });
        } else {
          this.manager = FactoryProjectSettings.mount(this.el, {
            tab, origin, embedded: true,
            onTab: id => document.getElementById("settings-tab-" + id)?.click()
          });
        }
      },
      updated() { this.manager.settingsTab(this.el.dataset.tab); },
      destroyed() { this.manager.destroy?.(); }
    },
    FactoryTabs: {
      mounted() {
        this.narrow = window.matchMedia("(max-width: 650px)");
        this.orient = () => this.el.setAttribute("aria-orientation", this.narrow.matches ? "horizontal" : "vertical");
        this.orient();
        this.narrow.addEventListener("change", this.orient);
        this.el.addEventListener("keydown", event => {
          const offset = {ArrowRight: 1, ArrowDown: 1, ArrowLeft: -1, ArrowUp: -1}[event.key];
          const tabs = Array.from(this.el.querySelectorAll("[role='tab']"));
          const current = tabs.indexOf(event.target);
          if ((!offset && !["Home", "End"].includes(event.key)) || current < 0) return;
          event.preventDefault();
          const index = offset ? (current + offset + tabs.length) % tabs.length : event.key === "Home" ? 0 : tabs.length - 1;
          tabs[index].focus();
          tabs[index].click();
        });
      },
      updated() { this.orient(); },
      destroyed() { this.narrow.removeEventListener("change", this.orient); }
    },
    FactoryNotifications: {
      mounted() {
        this.seen = new Set();
        this.enabled = sessionStorage.getItem("symphony-factory-alerts") === "enabled";
        this.capture(false);
        this.enable = async event => {
          const button = event.target.closest("[data-enable-factory-alerts]");
          if (!button) return;
          if (!("Notification" in window)) {
            button.textContent = "Browser alerts unavailable";
            return;
          }
          this.enabled = (await Notification.requestPermission()) === "granted";
          button.textContent = this.enabled ? "Browser alerts enabled" : "Browser alerts blocked";
          if (this.enabled) {
            sessionStorage.setItem("symphony-factory-alerts", "enabled");
            this.seen.clear();
            this.capture(true);
          }
        };
        document.addEventListener("click", this.enable);
      },
      updated() { this.capture(true); },
      destroyed() { document.removeEventListener("click", this.enable); },
      capture(notify) {
        const items = JSON.parse(this.el.dataset.attention || "[]");
        const current = new Set();
        for (const item of items) {
          const key = item.id + ":" + item.revision;
          current.add(key);
          if (notify && this.enabled && !this.seen.has(key) && window.Notification?.permission === "granted") {
            const alert = new Notification("Factory needs your input", {
              body: item.identifier + " needs attention. Open the dashboard to review it.",
              tag: "symphony:" + item.id
            });
            alert.onclick = () => window.focus();
          }
        }
        this.seen = current;
      }
    },
    FactoryStageInspector: {
      mounted() {
        this.select = event => {
          const button = event.target.closest("button[aria-controls][phx-click='inspect_stage']");
          if (button?.getAttribute("aria-controls") === this.el.id) {
            this.requested = button.getAttribute("phx-value-id");
            this.reveal();
          }
        };
        document.addEventListener("click", this.select);
      },
      updated() { this.reveal(); },
      reveal() {
        if (!this.requested || this.requested !== this.el.dataset.stage) return;
        this.requested = null;
        this.el.focus({ preventScroll: true });
        this.el.scrollIntoView({ block: "nearest" });
      },
      destroyed() { document.removeEventListener("click", this.select); }
    },
    FactoryStageNotice: {
      mounted() { this.announce(); },
      updated() { this.announce(); },
      announce() {
        const message = this.el.dataset.message;
        if (message && this.key !== this.el.dataset.observation) {
          this.key = this.el.dataset.observation;
          this.el.textContent = message;
        }
      }
    }
  };
})();
