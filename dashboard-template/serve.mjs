// Optional loopback preview. The standalone replay also runs directly from index.html.
import { createServer } from "node:http";
import { readFile } from "node:fs/promises";

const port = Number(process.env.FACTORY_PORT || 4173);
const runtimePort = process.env.SYMPHONY_PORT ? Number(process.env.SYMPHONY_PORT) : null;
for (const value of [port, ...(runtimePort === null ? [] : [runtimePort])]) {
  if (!Number.isInteger(value) || value < 1 || value > 65535) throw new Error("The port must be between 1 and 65535.");
}
const files = new Set(["index.html", "catalogue.html", "factory.css", "catalogue.css", "workflow.js", "components.js",
  "data.js", "patterns.js", "issue-examples.js", "issue-drawer.js", "issue-drawer.css", "workspace.js", "session.js",
  "event-table.js", "app.js", "catalogue.js", "manager-ui.js"]);
const mime = { html: "text/html", css: "text/css", js: "text/javascript" };

// Only observations for the exact running/blocked session can be attached.
async function addObservations(state) {
  if (!process.env.FACTORY_AGENT_FEED) return;
  try {
    const { observations } = JSON.parse(await readFile(process.env.FACTORY_AGENT_FEED, "utf8"));
    if (!Array.isArray(observations)) throw new Error("Invalid observation list");
    for (const run of [...(state.running || []), ...(state.blocked || [])]) {
      if (!run.session_id || run.session_id === "n/a") continue;
      const matches = observations.filter(item => item && item.issue_identifier === run.issue_identifier &&
        item.session_id === run.session_id && Number.isFinite(Date.parse(item.reported_at)) &&
        (!run.started_at || Date.parse(item.reported_at) >= Date.parse(run.started_at)));
      matches.sort((a, b) => Date.parse(b.reported_at) - Date.parse(a.reported_at));
      if (matches.length) run.factory = matches[0];
    }
  } catch {
    state.factory_notice = "The agent report could not be read. Runtime counts are available.";
  }
}

function reply(response, status, type, body) {
  response.writeHead(status, {
    "Content-Type": type.startsWith("image/") ? type : type + "; charset=utf-8", "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer"
  });
  response.end(body);
}

const server = createServer(async (request, response) => {
  if (!["127.0.0.1:" + port, "localhost:" + port].includes(request.headers.host)) {
    return reply(response, 403, "text/plain", "Open the loopback preview address.");
  }
  if (request.method !== "GET") return reply(response, 405, "text/plain", "GET only");
  const path = request.url.split("?")[0];
  if (["/design-system", "/design-system/", "/catalogue", "/catalogue/"].includes(path)) {
    response.writeHead(302, { Location: "/catalogue.html" + request.url.slice(path.length) });
    response.end(); return;
  }
  if (path === "/api/v1/state") {
    if (runtimePort === null) {
      return reply(response, 503, "application/json", JSON.stringify({ error: { message: "Set SYMPHONY_PORT to connect a local runtime." } }));
    }
    try {
      const upstream = await fetch("http://127.0.0.1:" + runtimePort + path, {
        signal: AbortSignal.timeout(4500), redirect: "error", headers: { Accept: "application/json" }
      });
      const state = await upstream.json();
      if (upstream.ok && !state.error) await addObservations(state);
      return reply(response, upstream.status, "application/json", JSON.stringify(state));
    } catch {
      return reply(response, 502, "application/json", JSON.stringify({ error: { message: "The local Symphony runtime is unreachable." } }));
    }
  }
  const name = path === "/" ? "index.html" : path.slice(1);
  if (!files.has(name)) return reply(response, 404, "text/plain", "File not found");
  try {
    reply(response, 200, mime[name.split(".").pop()], await readFile(new URL(name, import.meta.url)));
  } catch {
    reply(response, 404, "text/plain", "File not found");
  }
});
server.on("error", error => { console.error(error.message); process.exitCode = 1; });
server.listen(port, "127.0.0.1", () => console.log("Software Factory preview at http://127.0.0.1:" + port + "/"));
