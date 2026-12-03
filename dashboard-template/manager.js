window.FactoryProjectSettings = (() => {
  "use strict";
  const api = "/api/manager/v1/";
  const section = () => new URL(location.href).searchParams.get("tab") || "projects";

  function mount(root, { origin = "", tab, embedded = false, onTab } = {}) {
    async function request(route, options) {
      try {
        const response = await fetch(origin + api + route, {
          cache: "no-store", credentials: "omit", redirect: "error",
          signal: AbortSignal.timeout(options ? 20000 : 6000), ...options
        });
        const body = await response.json();
        if (response.ok && body && typeof body === "object" && !body.error) return body;
        if (typeof body?.error?.message === "string") {
          throw Object.assign(new Error(body.error.message), {
            code: body.error.code, state: body.state, unconfirmed: response.status >= 500
          });
        }
        throw new Error();
      } catch (error) {
        if (error.code) throw error;
        throw Object.assign(new Error("The manager did not return a usable response."), { unconfirmed: true });
      }
    }

    const manager = FactoryManagerUI.mount(root, {
      async read() {
        const state = await request("state");
        if (!Number.isInteger(state.revision) || typeof state.csrf !== "string" ||
          !Array.isArray(state.profiles) || !Array.isArray(state.connections)) {
          throw new Error("The manager returned an invalid state.");
        }
        return state;
      },
      async send(route, payload, csrf) {
        const result = await request(route, {
          method: "POST",
          headers: { "Content-Type": "application/json", "X-Symphony-CSRF": csrf },
          body: JSON.stringify(payload)
        });
        const expected = { inspect: "inspection", validate: "validation" }[route] || "state";
        if (!result[expected]) {
          throw Object.assign(new Error("The manager did not confirm the request."), { unconfirmed: true });
        }
        return result;
      },
      tab, embedded, onTab,
      onState(state, route) {
        if (embedded && route === "activate" && state.transition) {
          location.assign(origin + "/settings?tab=projects");
        } else if (!embedded && !state.transition && state.active?.available) {
          const dashboard = FactoryManagerUI.safeUrl(state.active.dashboard, "dashboard");
          if (dashboard) location.replace(new URL("/settings?tab=" + encodeURIComponent(section()), dashboard));
        }
      }
    });
    const refreshVisible = () => { if (!document.hidden && !root.closest("[hidden]")) void manager.refresh(); };
    document.addEventListener("visibilitychange", refreshVisible);
    const timer = setInterval(refreshVisible, 2500);
    return {
      ...manager,
      destroy() {
        clearInterval(timer);
        document.removeEventListener("visibilitychange", refreshVisible);
      }
    };
  }

  function bootstrap(root) {
    const manager = mount(root, {
      tab: section(),
      onTab(tab) {
        const url = new URL(location.href);
        url.searchParams.set("tab", tab);
        history.pushState(null, "", url);
      }
    });
    window.addEventListener("popstate", () => manager.settingsTab(section()));
  }

  return { mount, bootstrap };
})();

if (document.getElementById("manager")) FactoryProjectSettings.bootstrap(document.getElementById("manager"));
