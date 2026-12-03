"""Exercise packaged operator workflows with disposable Linear and Telegram data."""

import contextlib
import hashlib
import json
import os
import secrets
import shlex
import shutil
import subprocess
import threading
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

from run import CONTROL, LOOPBACK_HTTP, Runtime, control_sample_footprint, git, install_worker, pin_package, read_json, write_json
from telegram_fixture import Telegram
from tracker_fixture import Tracker, all_jobs, issue_uuid

API = "/api/operator/v1"
FACTORY_BASE = ""
PRIVATE_MARKERS = ["private-fixture-agent-result", "private-fixture-check-output"]
ACK = "--i-understand-that-this-will-be-running-without-the-usual-guardrails"


class RawRuntime(Runtime):
    def __init__(self, root, tracker, project, binary):
        super().__init__(root, tracker, project)
        self.binary = binary
        self.workspace = root / "legacy-workspace"
        self.workspace.mkdir(mode=0o700)
        self.state = self.workspace / ".symphony"
        self.workflow = self.repo / "fixture-workflow.md"
        self.env = {k: v for k, v in self.env.items() if not k.startswith("SYMPHONY_TEST_")}
        self.env["LINEAR_API_KEY"] = "symphony-local-fixture-legacy"
        mise = shutil.which("mise") or str(Path.home() / ".local/bin/mise")
        escript = shutil.which("escript") or subprocess.check_output(
            [mise, "exec", "--", "which", "escript"], cwd=CONTROL / "elixir", text=True).strip()
        node = shutil.which("node") or subprocess.check_output([mise, "which", "node"], text=True).strip()
        self.env["PATH"] = os.pathsep.join([str(Path(escript).parent), str(Path(node).parent), self.env["PATH"]])
        settings = {
            "tracker": {"kind": "linear", "provider": {"endpoint": tracker.endpoint(project),
                        "api_key": "$LINEAR_API_KEY", "project_slug": project["linear_project"]},
                        "active_states": ["Todo", "In Progress"], "terminal_states": ["Done"]},
            "polling": {"interval_ms": 400},
            "workspace": {"root": str(self.workspace)},
            "agent": {"max_concurrent_agents": 1, "max_turns": 1},
            "codex": {"command": shlex.join([str(root / "codex-fixture"), "app-server"])},
            "server": {"host": "127.0.0.1", "port": self.profile["port"]},
        }
        self.workflow.write_text("---\n" + json.dumps(settings) + "\n---\nInspect the saved local fixture files.\n")
        for job in (job for job in all_jobs(project) if job["requires_host"]):
            git(self.repo, "clone", self.profile["origin"], str(self.workspace / job["identifier"]))
        self.verify_checkout = self.workspace / project["verification"]["identifier"]

    def working_directory(self):
        return self.root

    def command(self, action):
        assert action == "start"
        return [str(self.binary), ACK, "--logs-root", str(self.workspace / "logs"), str(self.workflow)]


def request(runtime, path, *, body=None, method=None, headers=None):
    headers = dict(headers or {})
    if body is not None:
        headers["Content-Type"] = "application/json"
        body = json.dumps(body).encode()
    query = urllib.request.Request(runtime.url + path, data=body, headers=headers, method=method)
    try:
        with LOOPBACK_HTTP.open(query, timeout=5) as response:
            code, value = response.status, json.load(response)
    except urllib.error.HTTPError as error:
        code, value = error.code, json.load(error)
    if path.startswith("/api/v1/"):
        runtime.public_api_calls.add((query.get_method(), urllib.parse.urlsplit(path).path, code))
    return code, value


class Operator:
    def __init__(self, runtime, tracker, telegram):
        self.runtime = runtime
        self.project = runtime.project
        self.name = self.project["id"]
        self.tracker = tracker
        self.telegram = telegram
        self.codes = []
        self.read_token = secrets.token_urlsafe(32)
        self.write_token = secrets.token_urlsafe(32)
        owner_root = runtime.state.parent
        owner_root.mkdir(mode=0o700, parents=True, exist_ok=True)
        runtime.env.update(SYMPHONY_OPERATOR_READ_TOKEN=self.read_token, SYMPHONY_OPERATOR_WRITE_TOKEN=self.write_token,
                           SYMPHONY_TEST_TELEGRAM_ENDPOINT=telegram.endpoint,
                           SYMPHONY_TEST_TELEGRAM_STATE_ROOT=str(owner_root))
        self.scope = None

    def send(self, path, *, body=None, token=None, headers=None):
        headers = dict(headers or {})
        if token is not None:
            headers["Authorization"] = "Bearer " + token
        code, value = request(self.runtime, API + path, body=body, headers=headers)
        encoded = json.dumps(value)
        for private in [self.read_token, self.write_token, self.telegram.token(self.name), *PRIVATE_MARKERS]:
            assert private not in encoded, f"Unredacted data in {path}"
        return code, value

    def ready(self):
        def usable():
            status, body = self.send("/status", token=self.read_token)
            return body if status == 200 and body["issues"] else None
        result = self.runtime.wait(usable, "operator API and scoped issue board")
        assert self.scope in (None, result["scope"]), "The same runtime must retain its scope after restart"
        self.scope = result["scope"]
        assert result["runtime"]["tracker_project"] == self.project["linear_project"]
        return result

    def status(self, issue_id=None, **filters):
        if issue_id:
            filters["issue_id"] = issue_id
        query = "?" + urllib.parse.urlencode(filters) if filters else ""
        code, value = self.send("/status" + query, token=self.read_token)
        assert code == 200, (code, value)
        return value

    def action(self, action, target=None, *, expected="applied", code=None, operation_id=None):
        operation_id = operation_id or "qa-" + uuid.uuid4().hex
        body = {"operation_id": operation_id, "scope": self.scope, "action": action, "target": target or {}}
        status, accepted = self.send("/operations", body=body, token=self.write_token)
        assert status == 202 and accepted["status"] == "pending", (status, accepted)
        result = self.operation(operation_id)
        assert result["status"] == expected, result
        if code:
            assert result["code"] == code, result
        scoped = self.status(operation_id=operation_id)
        assert scoped["operation"] == result and scoped["scope"] == self.scope
        duplicate_status, duplicate = self.send("/operations", body=body, token=self.write_token)
        assert duplicate_status == 200 and duplicate == result, "Identical retries must return the retained receipt"
        self.codes.append(result)
        return result

    def operation(self, operation_id):
        def done():
            code, result = self.send("/operations/" + operation_id, token=self.read_token)
            assert code == 200, (code, result)
            return result if result["status"] != "pending" else None
        return self.runtime.wait(done, f"operation {operation_id}")

    def wait_status(self, issue_id, key, predicate):
        def seen():
            return next((item for item in self.status(issue_id)[key] if predicate(item)), None)
        return self.runtime.wait(seen, f"{key} for {issue_id}")

    def id(self, identifier):
        return next(issue_uuid(self.project, job) for job in all_jobs(self.project) if job["identifier"] == identifier)

    def revision(self, issue_id):
        [issue] = self.status(issue_id)["issues"]
        return issue["revision"]

    def begin(self, identifier):
        issue = self.id(identifier)
        with self.tracker.lock:
            assert self.tracker.states[issue] == "Backlog"
            self.tracker.states[issue] = "Todo"
            self.tracker.issues[self.name][issue]["updatedAt"] = self.tracker.next_revision()
        return issue

    def attempt_files(self, identifier):
        folder = self.runtime.root / "worker-runs" / self.name / identifier
        return sorted(folder.glob("*/events.jsonl"), key=lambda file: file.parent.stat().st_mtime_ns)

    def worker_event(self, identifier, attempt, event):
        def find():
            paths = self.attempt_files(identifier)
            if len(paths) > attempt:
                rows = [json.loads(line) for line in paths[attempt].read_text().splitlines()]
                match = next((row for row in rows if row["event"] == event), None)
                if match:
                    return paths[attempt].parent, match
        return self.runtime.wait(find, f"{identifier} worker event {event}")

    def metrics(self):
        return read_json(self.runtime.state / "project-metrics.json")

    def no_dispatch(self, identifier, count):
        issue = self.id(identifier)
        with self.tracker.lock:
            cut = len(self.tracker.requests)
        # Refresh exercises the same scheduler cycle as the periodic poll.
        for _ in range(3):
            code, payload = request(self.runtime, "/api/v1/refresh", method="POST")
            assert code == 202 and "requested_at" in payload

        def polled():
            with self.tracker.lock:
                return sum(project == self.name and operation == "SymphonyLinearPoll" and issue in ids
                           for project, operation, ids in self.tracker.requests[cut:]) >= 4
        self.runtime.wait(polled, f"multiple poll opportunities while {identifier} stays held")
        state = self.status(issue)
        assert state["intake"] == {"paused": False, "available": True}
        assert not state["running"] and len(self.attempt_files(identifier)) == count
        code, payload = request(self.runtime, "/api/v1/state")
        assert code == 200 and all(row["issue_id"] != issue for row in payload["retrying"])
        assert self.tracker.states[issue] == "Todo"

    def reset(self):
        self.runtime.stop()
        self.runtime.start()
        self.ready()


class Browser:
    def __init__(self, browser, operator, capture):
        self.browser = browser
        self.operator = operator
        self.capture = capture
        self.routes = {}
        self.context = self.new_context()
        self.page = None
        self.fresh_page()

    def new_context(self, **options):
        context = self.browser.new_context(**options)
        context.route("**/*", lambda route: route.continue_() if
                      route.request.url.startswith(self.operator.runtime.url + "/") else route.abort())
        return context

    def fresh_page(self):
        if self.page:
            self.page.close()
        self.page = self.context.new_page()
        self.page.set_default_timeout(15_000)

    def go(self, path, *, absolute=False):
        if not absolute and FACTORY_BASE:
            suffix = path[1:] if path == "/" or path.startswith("/?") else path
            path = FACTORY_BASE + suffix
        response = self.page.goto(self.operator.runtime.url + path, wait_until="domcontentloaded")
        assert response is not None and response.status == 200, path
        self.routes[urllib.parse.urlsplit(path).path] = urllib.parse.urlsplit(response.url).path
        self.page.locator("[data-phx-main].phx-connected").wait_for(state="attached")

    def reload(self):
        response = self.page.reload(wait_until="domcontentloaded")
        assert response is not None and response.status == 200
        self.page.locator("[data-phx-main].phx-connected").wait_for(state="attached")

    def pair(self, *, connected=False, practice=False):
        op = self.operator
        self.go("/settings?tab=telegram")
        if not connected:
            assert op.status()["telegram"]["status"] == "not connected"
            self.page.get_by_label("Bot token", exact=True).fill(op.telegram.token(op.name))
            self.button("Connect dedicated bot").click()
        link = self.page.get_by_role("link", name="Pair my private Telegram chat", exact=True)
        old_url = link.get_attribute("href") if not connected else None
        if connected:
            self.page.once("dialog", lambda dialog: dialog.accept())
        self.button("Generate a new pairing link").click()
        if old_url:
            self.page.wait_for_function("old => [...document.links].some(a => a.href.includes('t.me/') && a.href !== old)", arg=old_url)
        new_url = link.get_attribute("href")
        code = urllib.parse.parse_qs(urllib.parse.urlsplit(new_url).query)["start"][0]
        if old_url:
            old_code = urllib.parse.parse_qs(urllib.parse.urlsplit(old_url).query)["start"][0]
            stale = op.telegram.message(op.name, "/start " + old_code)
            op.runtime.wait(lambda: op.telegram.consumed(op.name, stale), "old pairing code delivered")
            assert op.status()["telegram"]["status"] == "waiting for private pairing"
        event = op.telegram.message(op.name, "/start " + code)
        op.runtime.wait(lambda: op.telegram.consumed(op.name, event) and
                        op.status()["telegram"]["status"] == "connected", "private Telegram pairing")
        if practice:
            self.button("Send test question").click()
            practice_message = bot_question(op, "TEST ONLY")
            event, _ = op.telegram.callback(op.name, practice_message, "Option 1")
            op.runtime.wait(lambda: op.telegram.consumed(op.name, event) and
                            op.status()["telegram"]["last_test_status"] == "accepted", "test callback")

    def button(self, name, scope=None):
        return (scope or self.page).get_by_role("button", name=name, exact=True)

    def drawer(self, identifier):
        self.go("/board?" + urllib.parse.urlencode({"issue": identifier}))
        result = self.page.get_by_role("dialog", name="Issue details", exact=True)
        result.wait_for()
        return result

    def refresh_issue(self, issue_id):
        op = self.operator
        self.go("/board")
        self.button("Refresh board").click()
        fresh = op.tracker.issue(op.project, issue_id)["updatedAt"]
        op.wait_status(issue_id, "issues", lambda row: row["revision"] == fresh)

    def screenshot(self, scene, *, focus=None, require_dialog=False):
        if not self.capture:
            return
        folder = self.operator.runtime.root / "screenshots"
        folder.mkdir(exist_ok=True)
        geometry = []
        for width in (1440, 650, 390):
            context = self.new_context(viewport={"width": width, "height": 840}, device_scale_factor=1)
            try:
                page = context.new_page()
                response = page.goto(self.page.url, wait_until="domcontentloaded")
                assert response is not None and response.status == 200
                page.locator("[data-phx-main].phx-connected").wait_for(state="attached")
                if require_dialog:
                    page.get_by_role("dialog", name="Owner request", exact=True).wait_for()
                if focus:
                    target = page.locator(focus)
                    target.wait_for()
                    target.evaluate("(node) => node.scrollIntoView({block: 'center', behavior: 'instant'})")
                page.evaluate("() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))")
                boxes = page.evaluate("""selector => {
                    const box = (element) => {
                        if (!element) return null;
                        const rect = element.getBoundingClientRect();
                        return {x: rect.x, y: rect.y, width: rect.width, height: rect.height};
                    };
                    return {
                        pageWidth: document.documentElement.scrollWidth,
                        viewportHeight: window.innerHeight,
                        scrollY: window.scrollY,
                        main: box(document.querySelector('main')),
                        dialog: box([...document.querySelectorAll('dialog[open]')].at(-1)),
                        focus: selector ? box(document.querySelector(selector)) : null,
                        mastCount: document.querySelectorAll('.brand').length
                    };
                }""", focus)
                assert boxes["viewportHeight"] == 840 and boxes["mastCount"] == 1
                if focus:
                    assert 0 <= boxes["focus"]["y"] < 780, (scene, width, boxes["focus"])
                page.screenshot(path=folder / f"{scene}-{width}x840.png", animations="disabled", full_page=False)
                geometry.append({"viewport": [width, 840], **boxes})
            finally:
                context.close()
        write_json(folder / f"{scene}-geometry.json", geometry)

    def request_dialog(self, identifier, action):
        self.button(action, self.drawer(identifier)).click()
        dialog = self.page.get_by_role("dialog", name="Owner request", exact=True)
        dialog.wait_for()
        return dialog

    def enter_answer(self, identifier, *, written=None, option=0, scene=None):
        dialog = self.request_dialog(identifier, "Answer question" if written is not None else "Review decision")
        submit = self.button("Save answer", dialog)
        if scene:
            self.screenshot(scene, require_dialog=True)
        if written is not None:
            dialog.get_by_label("Your answer", exact=True).fill(written)
        else:
            dialog.get_by_role("radio").nth(option).check()
        return submit

    def view_saved_answer(self, identifier):
        return self.request_dialog(identifier, "View request")

    def queue_saved_answer(self, identifier):
        self.button("Queue next run", self.view_saved_answer(identifier)).click()


def bot_question(operator, text, *, after=0, numbered=False):
    def seen():
        return next((message for message in reversed(operator.telegram.messages(operator.name))
                     if message["message_id"] > after and text in message["text"] and
                     (not numbered or message.get("reply_markup", {}).get("inline_keyboard"))), None)
    return operator.runtime.wait(seen, "matching private Telegram question")


def tracking_server(cleanup, server):
    cleanup.enter_context(server)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    cleanup.callback(server.shutdown)
    return server


def run_critical(root, *, capture=False):
    try:
        from playwright.sync_api import sync_playwright
    except ImportError as error:
        raise RuntimeError("--critical-workflows requires Playwright and Chromium. See docs/PROJECT-PROFILES.md.") from error
    from critical_cases import check_critical_cases

    if not (CONTROL / "elixir/bin/symphony").is_file():
        raise RuntimeError("Build the tested worktree first: cd elixir && mise exec -- mix build")
    shipping = pin_package(root)
    binary = shipping / "elixir/bin/symphony"
    binary_hash = hashlib.sha256(binary.read_bytes()).hexdigest()
    before = control_sample_footprint()
    namespace = root.name.rsplit("-", 1)[-1].replace("_", "x")
    with contextlib.ExitStack() as cleanup:
        tracker = tracking_server(cleanup, Tracker(namespace, critical=True))
        telegram = tracking_server(cleanup, Telegram(p["id"] for p in tracker.projects))
        runtimes = [Runtime(root, tracker, project) for project in tracker.projects[:2]]
        runtimes.append(RawRuntime(root, tracker, tracker.projects[2], binary))
        install_worker(root, runtimes)
        operators = [Operator(runtime, tracker, telegram) for runtime in runtimes]
        for index, op in enumerate(operators):
            runtime = op.runtime
            cleanup.callback(runtime.stop)
            if index < 2:
                runtime.launcher = shipping / "scripts/symphony_project.py"
                runtime.check()
            runtime.start()
        for op in operators:
            op.ready()
        for runtime in runtimes[:2]:
            runtime.evidence()
        playwright = cleanup.enter_context(sync_playwright())
        chrome = os.environ.get("SYMPHONY_FIXTURE_CHROME")
        browser = playwright.chromium.launch(executable_path=chrome) if chrome else playwright.chromium.launch()
        cleanup.callback(browser.close)
        browsers = [Browser(browser, operator, capture) for operator in operators]
        cases = check_critical_cases(operators, browsers)
        assert not tracker.errors and not telegram.errors, (tracker.errors, telegram.errors)
        assert control_sample_footprint() == before, "Fixture wrote sample work into Symphony"
        assert hashlib.sha256(binary.read_bytes()).hexdigest() == binary_hash, "Tested escript changed during the run"
        result = {"escript_sha256": binary_hash, "cases": cases,
                  "operations": {op.name: op.codes for op in operators}}
        result["routes"] = {
            "dashboard_base": FACTORY_BASE or "/",
            "browser": {b.operator.name: dict(sorted(b.routes.items())) for b in browsers},
            "public_api": {
                op.name: [{"method": method, "path": path, "status": code}
                          for method, path, code in sorted(op.runtime.public_api_calls)]
                for op in operators
            },
        }
        if capture:
            result["screenshots"] = str(root / "screenshots")
        write_json(root / "critical-fixture-report.json", result)
        return result
