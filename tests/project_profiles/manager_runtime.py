"""Exercise the project manager with disposable Git, Linear and app-server data."""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
from urllib.error import HTTPError, URLError
from urllib.request import Request

from run import CONTROL, LOOPBACK_HTTP, Runtime, free_port, install_worker
from tracker_fixture import EMPTY_PAGE, STATE_TYPES, Tracker, issue_uuid, linear_issue, state_value


class ManagerTracker(Tracker):
    def __init__(self):
        super().__init__(os.urandom(6).hex())
        self.keys = {f"manager-fixture-{project['id']}": project for project in self.projects}
        self.manager_endpoint = f"http://127.0.0.1:{self.server_port}/manager/graphql"
        self.credentials_used = set()

    def add_waiting_stock_issue(self):
        project = self.projects[0]
        job = {**project["jobs"][0], "identifier": "ENG-43", "title": "Check a separate stock calculation"}
        project["extra"] = [job]
        identifier = issue_uuid(project, job)
        self.states[identifier] = "Backlog"
        self.jobs[identifier] = job
        self.issues[project["id"]][identifier] = linear_issue(
            project, job, "Backlog", self.endpoint(project).removesuffix("/graphql")
        )
        return identifier

    def respond(self, path, authorization, payload):
        assert path == "/manager/graphql", "Use only the local manager fixture endpoint"
        project = self.keys.get(authorization)
        assert project, "The runtime must use its selected fixture credential"
        query = payload["query"]
        if "query SymphonyManagerConnection" in query:
            return {"data": {"viewer": {"id": project["id"]}}}
        if "query SymphonyManagerProject" in query:
            slug = project["linear_project"]
            if payload["variables"] != {"projectSlug": slug}:
                return {"data": {"project": None}}
            page = {"hasNextPage": False}
            states = STATE_TYPES | {"In Review": "started"}
            states = {"nodes": [{"name": name, "type": kind} for name, kind in states.items()], "pageInfo": page}
            return {"data": {"project": {
                "id": slug + "-project", "slugId": slug, "name": project["name"], "archivedAt": None,
                "url": f"https://linear.app/fixture/project/{slug}/overview",
                "teams": {"nodes": [{"states": states}], "pageInfo": page},
            }}}
        self.credentials_used.add((project["id"], authorization))
        if query.startswith("query($id:String!,$after:String)") and "issues(first:100" in query:
            assert payload["variables"] == {"id": project["linear_project"], "after": None}
            issues = [{**item, "state": state_value(project, self.states[identifier])}
                      for identifier, item in self.issues[project["id"]].items()]
            return {"data": {"project": {"issues": {"nodes": issues, "pageInfo": EMPTY_PAGE}}}}
        return super().respond(f"/{project['id']}/graphql", "symphony-local-fixture", payload)


def isolated_environment(root, runtime, tracker):
    private_home = root / "home"
    private_home.mkdir(mode=0o700)
    bins = [
        str(Path(subprocess.check_output(["mise", "which", tool], cwd=CONTROL / "elixir", text=True).strip()).parent)
        for tool in ("erl", "elixir")
    ]
    mise = root / "mise"
    mise.write_text('#!/bin/sh\n[ "$1" = "exec" ] && [ "$2" = "--" ] || exit 2\nshift 2\nexec "$@"\n')
    mise.chmod(0o700)
    return dict(
        runtime.env, HOME=str(private_home),
        CODEX_HOME=runtime.env.get("CODEX_HOME") or str(Path.home() / ".codex"),
        PATH=os.pathsep.join([str(root), *bins, runtime.env.get("PATH", os.defpath)]),
        SYMPHONY_TEST_LINEAR_ENDPOINT=tracker.manager_endpoint, LINEAR_API_KEY="intentionally-wrong-inherited-key",
    )


class Manager:
    def __init__(self, root, tracker, runtimes, cleanup):
        self.root = root
        self.cleanup = cleanup
        self.crashed = set()
        self.url = f"http://127.0.0.1:{free_port()}"
        self.env = isolated_environment(root, runtimes[0], tracker)
        state_home = Path(self.env["SYMPHONY_STATE_HOME"])
        state_home.mkdir(mode=0o700)
        self.arguments = ["serve", "--port", self.url.rsplit(":", 1)[1]]
        self.launch()

    def launch(self):
        self.child = self.start(CONTROL / "scripts/symphony_manager.py", self.arguments, "manager", self.cleanup)
        self.wait(self.state, "Projects manager")

    def interrupt(self):
        self.crashed.add(self.child.pid)
        self.child.kill()
        self.child.wait(timeout=10)
        self.launch()

    def start(self, script, arguments, log, cleanup):
        with (self.root / (log + ".log")).open("a") as output:
            child = subprocess.Popen([sys.executable, "-B", str(script), *arguments], env=self.env,
                                     stdout=output, stderr=subprocess.STDOUT)
        cleanup.callback(self.stop, child, log)
        return child

    def stop(self, child, log):
        if child.poll() is None:
            child.terminate()
            child.wait(timeout=20)
        if log == "manager" and child.pid not in self.crashed:
            assert child.returncode == 0, (self.root / "manager.log").read_text()

    def wait(self, predicate, label, timeout=45):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                if value := predicate():
                    return value
            except (URLError, ConnectionError, TimeoutError, FileNotFoundError):
                pass
            time.sleep(0.1)
        logs = "\n".join(path.read_text(errors="replace")[-1600:] for path in self.root.glob("*.log"))
        raise AssertionError(f"Timed out waiting for {label}\n{logs}")

    def request(self, action, body=None, *, state=None, expect=200):
        request = Request(self.url + "/api/manager/v1/" + action)
        if body is not None:
            state = self.state() if state is None else state
            request.add_header("Content-Type", "application/json")
            request.add_header("X-Symphony-CSRF", state["csrf"])
            request.add_header("Origin", self.url)
            request.data = json.dumps({"revision": state["revision"], **body}).encode()
        try:
            with LOOPBACK_HTTP.open(request, timeout=15) as response:
                code, payload = response.status, response.read()
        except HTTPError as error:
            code, payload = error.code, error.read()
        assert code == expect, (action, code, payload)
        return json.loads(payload)

    def state(self):
        return self.request("state")

    def save(self, runtime, owner):
        identifier = runtime.project["id"]
        self.request("connections", {"name": identifier.title(), "key": "manager-fixture-" + identifier})
        connection = next(item for item in self.state()["connections"] if item["name"] == identifier.title())
        draft = self.request("inspect", {"repository": str(runtime.repo)})["inspection"]["draft"]
        draft.update(name=runtime.project["name"], port=runtime.profile["port"], connection_id=connection["id"],
                     intake_owner=owner, guidance=["AGENTS.md"])
        check = self.request("validate", {"profile": draft})["validation"]
        assert check["valid"] and check["name"] == runtime.project["name"], check
        draft["validation"] = check["validation"]
        self.request("save", {"profile": draft})
        return draft["id"]

    def active(self, identifier):
        def selected():
            state = self.state()
            active = state["active"]
            assert not state["transition"] or state["transition"]["phase"] != "failed", state["transition"]
            return active if active and active["project"] == identifier and active["available"] and not state["transition"] else None
        return self.wait(selected, f"the paused {identifier} dashboard")


def queue_draining_answer(manager, runtime, project_id, issue_id):
    from critical_workflows import Browser
    from playwright.sync_api import sync_playwright

    identifier = runtime.project["jobs"][0]["identifier"]
    attempts = runtime.root / "worker-runs" / runtime.project["id"] / identifier
    operator_file = Path(manager.env["SYMPHONY_STATE_HOME"]) / "projects" / project_id / ".symphony/operator-state.json"

    def request():
        record = json.loads(operator_file.read_text())
        return record.get("owner_requests", {}).get(issue_id, {})

    manager.wait(lambda: request().get("phase") == "live", "the active owner's question")
    first, = attempts.iterdir()
    (first / "command").write_text("eof\n")
    manager.wait(lambda: request().get("phase") == "held", "the exited worker's saved request")

    with sync_playwright() as playwright:
        chrome = os.environ.get("SYMPHONY_FIXTURE_CHROME")
        browser = playwright.chromium.launch(executable_path=chrome) if chrome else playwright.chromium.launch()
        try:
            view = Browser(browser, SimpleNamespace(runtime=runtime), False)
            view.enter_answer(identifier).click()
            receipt = manager.wait(lambda: request().get("receipt"), "the original owner's saved answer")
            view.queue_saved_answer(identifier)
        finally:
            browser.close()

    def successor():
        for attempt in attempts.iterdir():
            events = attempt / "events.jsonl"
            if attempt == first or not events.is_file():
                continue
            for row in events.read_text().splitlines():
                event = json.loads(row)
                if event["event"] == "receipt":
                    assert event["receipt_id"] == receipt["id"] and event["source"] == "browser"
                    return attempt
        return None

    return manager.wait(successor, "the exact saved answer in a successor during the handoff")


def exercise(manager, runtimes, tracker, next_issue, owner_drain):
    stock, transit = runtimes
    first = manager.save(stock, "symphony")
    second = manager.save(transit, "symphony")
    assert manager.state()["active"] is None
    manager.request("activate", {"project": first})
    active = manager.active(first)
    assert active["intake"] == "paused" and active["owner"] == "symphony"
    assert not list(stock.repo.glob(".ai/work/*"))
    manager.request("intake", {"project": first, "action": "resume"})
    evidence, = manager.wait(lambda: list(stock.repo.glob(".ai/work/*/fixture-turns.jsonl")), "native delivery evidence")
    admitted_issue = issue_uuid(stock.project, stock.project["jobs"][0])
    tracker.states[admitted_issue] = "In Progress"
    manager.request("activate", {"project": second})

    def busy():
        state = manager.state()
        transition = state["transition"]
        if transition and transition.get("issue") == stock.project["jobs"][0]["identifier"]:
            assert transition["phase"] == "draining" and state["active"]["project"] == first
            return state
        return None

    waiting = manager.wait(busy, "the outgoing issue to block the handoff")
    manager.request("intake", {"project": first, "action": "resume"}, state=waiting, expect=409)
    manager.interrupt()
    old = manager.wait(busy, "the same active issue after manager restart")
    assert old["transition"]["id"] == waiting["transition"]["id"]
    tracker.states[next_issue] = "Todo"
    if owner_drain:
        successor = queue_draining_answer(manager, stock, first, admitted_issue)
    else:
        Path(stock.project["completion_gate"]).touch()
    attempts = manager.wait(lambda: (rows if len(rows := evidence.read_text().splitlines()) >= 2 else None),
                            "the admitted issue to retry during the handoff")
    assert len(attempts) == 2 and all(json.loads(row)["issue_id"] == admitted_issue for row in attempts)
    assert busy()["active"]["intake"] == "paused"
    assert tracker.states[next_issue] == "Todo"
    if owner_drain:
        (successor / "command").write_text("ack\n")
    else:
        Path(stock.project["retry_completion_gate"]).touch()
    active = manager.active(second)
    assert active["intake"] == "paused" and active["owner"] == "symphony"
    manager.request("intake", {"project": first, "action": "resume"}, state=old, expect=409)
    manager.request("intake", {"project": first, "action": "resume"}, expect=409)
    manager.request("intake", {"project": second, "action": "resume"})
    assert manager.state()["active"]["intake"] == "enabled"
    manager.request("intake", {"project": second, "action": "pause"})
    assert manager.state()["active"]["intake"] == "paused"
    manager.request("activate", {"project": first})
    returned = manager.active(first)
    assert returned["owner"] == "symphony" and returned["intake"] == "paused"
    assert not list(transit.repo.glob(".ai/work/*"))
    assert len(list(stock.repo.glob(".ai/work/*/fixture-turns.jsonl"))) == 1
    assert tracker.states[next_issue] == "Todo"
    assert tracker.credentials_used == set(zip(("stockroom", "transit"), ("manager-fixture-stockroom", "manager-fixture-transit")))
    assert not tracker.errors, tracker.errors
    return {"native_issue": stock.project["jobs"][0]["identifier"], "attempts_during_handoff": len(attempts),
            "owner_answer_successor": owner_drain, "paused_destination": active["owner"],
            "handoff_recovered": True, "paused_return": returned["owner"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--serve", action="store_true", help="Keep the empty Projects manager open for browser verification")
    mode.add_argument("--owner-drain", action="store_true", help="Exercise a saved owner answer during handoff through Chrome")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="sm-fixture-", dir="/tmp") as directory, ManagerTracker() as tracker, ExitStack() as cleanup:
        root = Path(directory).resolve()
        next_issue = None if args.serve else tracker.add_waiting_stock_issue()
        threading.Thread(target=tracker.serve_forever, daemon=True).start()
        cleanup.callback(tracker.shutdown)
        runtimes = [Runtime(root, tracker, project) for project in tracker.projects]
        for issue_id in tracker.issues["transit"]:
            tracker.states[issue_id] = "Backlog"  # Keep the destination idle until the fixture resumes its intake.
        if args.owner_drain:
            runtimes[0].project["jobs"][0]["protocol"] = "numbered"
        elif not args.serve:
            runtimes[0].project["completion_gate"] = str(root / "finish-stockroom")
            runtimes[0].project["retry_completion_gate"] = str(root / "finish-stockroom-retry")
        install_worker(root, runtimes)
        manager = Manager(root, tracker, runtimes, cleanup)
        if args.serve:
            print(json.dumps({"url": manager.url, "repositories": [
                {"path": str(r.repo), "key": "manager-fixture-" + r.project["id"],
                 "slug": r.project["linear_project"], "name": r.project["name"]} for r in runtimes
            ]}), flush=True)
            sys.stdin.readline()
        else:
            print(json.dumps(exercise(manager, runtimes, tracker, next_issue, args.owner_drain)))


if __name__ == "__main__":
    main()
