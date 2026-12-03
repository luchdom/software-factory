"""Exercise two project profiles via the real local Symphony escript.

Build with `mise exec -- mix build` in elixir/ first. Pass --serve to keep the
sample dashboards running for browser QA, --critical-workflows for the
disposable write and recovery checks, or --keep to retain fixture data.
"""

import argparse
import contextlib
import hashlib
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

from tracker_fixture import PROJECTS, Tracker, all_jobs, issue_uuid

HERE = Path(__file__).resolve().parent
CONTROL = HERE.parents[1]
LAUNCHER = CONTROL / "scripts/symphony_project.py"
LOOPBACK_HTTP = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def git(cwd, *args):
    return subprocess.check_output(["git", *args], cwd=cwd, text=True, stderr=subprocess.PIPE).strip()


def write_json(path, contents):
    path.write_text(json.dumps(contents, indent=2) + "\n")


def control_sample_footprint():
    # Scope this check to workspaces and sample files; unrelated Symphony edits may be in progress.
    names = {job["module"] + ".py" for project in PROJECTS for job in project["jobs"]}
    if (CONTROL / ".git").exists():
        worktrees = git(CONTROL, "worktree", "list", "--porcelain")
    else:
        worktrees = sorted(path.name for path in (CONTROL / ".ai/worktrees").glob("*"))
    return (worktrees,
            {name for name in names if (CONTROL / name).exists()},
            set((CONTROL / ".ai/work").glob("*/fixture-turns.jsonl")))


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def make_project(root, project):
    repo = root / project["id"]
    origin = root / (project["id"] + ".git")
    git(root, "init", "--bare", "-b", "main", str(origin))
    git(root, "init", "-b", "main", str(repo))
    git(repo, "config", "core.hooksPath", os.devnull)
    git(repo, "remote", "add", "origin", str(origin))
    (repo / ".gitignore").write_text("/.ai/worktrees/\n/.ai/work/\n__pycache__/\n")
    (repo / "AGENTS.md").write_text("# Product checks\n\nRun the check for the calculation you change.\n")
    (repo / ".ai").mkdir()
    write_json(repo / ".ai/workflow.json", {"schemaVersion": 1, "repositoryKey": project["id"],
                                            "linear": {"projectSlug": project["linear_project"]}, "symphony": {"promoteBacklog": False}})
    for job in project["jobs"] + ([project["verification"]] if "verification" in project else []):
        (repo / (job["module"] + ".py")).write_text(job["broken"])
        function = job["cases"][0].split("(", 1)[0]
        code = f"from {job['module']} import {function}\n\n"
        code += "\n".join("assert " + case for case in job["cases"]) + "\n"
        check = "check_" + job["module"] + ".py"
        (repo / check).write_text(code)
        initial = subprocess.run([sys.executable, "-B", check], cwd=repo, capture_output=True)
        assert initial.returncode != 0 and b"AssertionError" in initial.stderr, "Sample must reproduce its product defect"
    if "verification" in project:
        scripts = repo / "scripts"
        scripts.mkdir()
        (scripts / "workspace.mjs").write_text(
            "import assert from 'node:assert/strict'\n"
            "import { readFileSync } from 'node:fs'\n"
            "assert.deepEqual(process.argv.slice(2), ['e2e'])\n"
            "console.log('private-fixture-check-output')\n"
            "assert.equal(readFileSync('check-input.txt', 'utf8'), 'pass\\n')\n"
        )
        (repo / "check-input.txt").write_text("pass\n")
    git(repo, "add", "--all")
    git(repo, "-c", "user.email=fixture@example.invalid", "-c", "user.name=Project fixture",
        "-c", "commit.gpgsign=false", "commit", "-m", "Seed sample product")
    git(repo, "-c", "protocol.file.allow=always", "push", "-u", "origin", "main")

    profile = {k: project[k] for k in ("id", "name", "linear_project")}
    profile.update(id=project["profile_id"], repository_key=project["id"], repository=str(repo), origin=str(origin),
                   base_branch="main", port=free_port(), guidance=["AGENTS.md"])
    if project["id"] == "stockroom":
        profile["verification"] = [sys.executable, "-B", "check_stock.py"]
    if any(job.get("protocol") == "automatic" for job in project.get("extra", [])):
        helper = root / "fixture_host_check.py"
        shutil.copy2(HERE / "fixture_host_check.py", helper)
        profile["automatic_verification"] = {
            "stage": "qa",
            "steps": [
                {"label": "Prepare the stock tests", "kind": "prepare", "argv": [sys.executable, "-B", str(helper), "prepare"]},
                {"label": "Check the stock calculation", "kind": "check", "argv": [sys.executable, "-B", str(helper), "check"]},
            ],
        }
    path = root / (project["id"] + ".json")
    write_json(path, profile)
    return profile, path


def read_json(path):
    return json.loads(path.read_text())


def http(url, path="/", method="GET"):
    request = urllib.request.Request(url + path, method=method)
    with LOOPBACK_HTTP.open(request, timeout=1) as response:
        return response.read().decode()


def install_worker(root, runtimes):
    manifest = []
    for runtime in runtimes:
        project = runtime.project
        binding = {**project, "repository": str(runtime.repo),
                   "jobs": [{**job, "uuid": issue_uuid(project, job)} for job in all_jobs(project)]}
        if hasattr(runtime, "workspace"):
            binding["raw_workspace"] = str(runtime.workspace)
        manifest.append(binding)
    write_json(root / "fixture-projects.json", manifest)
    executable = root / "codex-fixture"
    shutil.copyfile(HERE / "codex_fixture.py", executable)
    shutil.copyfile(HERE / "critical_protocol.py", root / "critical_protocol.py")
    executable.chmod(0o700)


def pin_package(root):
    shipping = root / "shipping"
    for name in ("elixir/bin/symphony", "elixir/mise.toml", "profiles/inventory.example.json",
                 "scripts/symphony_project.py", "scripts/symphony_workspace.py", "scripts/symphony_verify.py",
                 "scripts/symphony_verify_source.py", "scripts/symphony_publish.py", "scripts/symphony_github.py",
                 "scripts/symphony_reviews.py", "workflows/WORKFLOW.md", "workflows/software-factory-v1.md",
                 "workflows/roles/workflow-coordinator.md"):
        target = shipping / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(CONTROL / name, target)
    return shipping


class Runtime:
    def __init__(self, root, tracker, project):
        self.project = project
        self.root = root
        self.launcher = LAUNCHER
        self.profile, self.path = make_project(root, project)
        self.url = f"http://127.0.0.1:{self.profile['port']}"
        self.proc = None
        self.log = root / (project["id"] + ".log")
        self.public_api_calls = set()
        # Only the launcher, local Git, mise and the installed delivery registry need host paths.
        self.env = {key: os.environ[key] for key in ("HOME", "PATH", "TMPDIR", "LANG", "CODEX_HOME")
                    if key in os.environ}
        self.env.update(SYMPHONY_STATE_HOME=str(root / "state"),
                        LUCHDOM_DELIVERY_STATE_HOME=str(root / "delivery-registry"),
                        SYMPHONY_TEST_LINEAR_ENDPOINT=tracker.endpoint(project),
                        SYMPHONY_TEST_CODEX=str(root / "codex-fixture"),
                        SYMPHONY_TEST_POLL_INTERVAL_MS="400",
                        LINEAR_API_KEY="symphony-local-fixture", GIT_TERMINAL_PROMPT="0",
                        ERL_FLAGS="+S 2:2", PYTHONDONTWRITEBYTECODE="1")
        self.state = root / "state" / "projects" / self.profile["id"] / ".symphony"
        self.repo = Path(self.profile["repository"])

    def command(self, action):
        return [sys.executable, "-B", str(self.launcher), action, str(self.path)]

    def check(self):
        subprocess.run(self.command("check"), cwd=CONTROL, env=self.env, check=True, capture_output=True)

    def working_directory(self):
        return CONTROL

    def start(self):
        with self.log.open("a") as output:
            self.proc = subprocess.Popen(self.command("start"), cwd=self.working_directory(), env=self.env,
                                         stdout=output, stderr=subprocess.STDOUT, start_new_session=True)

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                # This private process group contains only this disposable fixture's launcher and children.
                os.killpg(self.proc.pid, signal.SIGKILL)
                self.proc.wait(timeout=5)
                raise AssertionError(f"Fixture launcher failed to shut down: {self.project['id']}")

    def crash(self):
        """Kill the exact runtime child of this disposable, signal-forwarding launcher."""
        self.verify_alive()
        rows = subprocess.check_output(["ps", "-axo", "pid=,ppid=,pgid=,command="], text=True).splitlines()
        children = [row.split(None, 3) for row in rows if row.strip()]
        owner = str(self.state.parent)
        pid, _, group, command = next(row for row in children
                                     if row[1] == str(self.proc.pid) and "/bin/symphony" in row[3] and owner in row[3])
        assert pid == group and str(self.root) in command, "Only the isolated fixture process group may be stopped"
        os.killpg(int(group), signal.SIGKILL)
        self.proc.wait(timeout=10)
        assert self.proc.returncode != 0

    def verify_alive(self):
        if self.proc.poll() is not None:
            raise AssertionError(f"{self.project['id']} exited {self.proc.returncode}; see {self.log}")

    def wait(self, predicate, reason, timeout=75):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.verify_alive()
            try:
                value = predicate()
            except (FileNotFoundError, urllib.error.URLError, TimeoutError, json.JSONDecodeError):
                value = False
            if value:
                return value
            time.sleep(0.15)
        runtime_logs = list((self.state.parent / "logs").rglob("symphony.log*"))
        excerpts = [p.read_text(errors="replace")[-1600:] for p in [self.log, *runtime_logs[-1:]] if p.is_file()]
        raise AssertionError(f"{self.project['id']}: timed out waiting for {reason}\n" + "\n".join(excerpts))

    def evidence(self):
        def ready():
            holds = read_json(self.state / "operator-state.json")["holds"]
            for job in self.project["jobs"]:
                hold = holds.get(issue_uuid(self.project, job), {})
                if hold.get("reason") != "awaiting_review" or hold.get("recovered"):
                    return False
            return True

        self.wait(ready, "durable awaiting-review holds")
        traces = []
        for path in (self.repo / ".ai/work").glob("*/fixture-turns.jsonl"):
            lines = path.read_text().splitlines()
            assert len(lines) == 1, f"Unexpected repeat dispatch for {path}"
            traces.append(json.loads(lines[0]))
        by_id = {t["issue_id"]: t for t in traces}
        jobs = self.project["jobs"]
        assert set(by_id) == {issue_uuid(self.project, job) for job in jobs}
        histories = [read_json(path) for path in (self.state / "history").glob("*.json")]
        assert {h["issue_id"] for h in histories} == set(by_id)
        assert all(h["status"] == "completed" for h in histories)
        registered = git(self.repo, "worktree", "list", "--porcelain").splitlines()
        result = []
        for job in jobs:
            trace = by_id[issue_uuid(self.project, job)]
            cwd, folder = (Path(trace[name]) for name in ("workspace", "artifact_folder"))
            assert f"worktree {cwd}" in registered and f"branch refs/heads/{trace['branch']}" in registered
            assert cwd.parent == self.repo / ".ai/worktrees"
            assert folder.parent == self.repo / ".ai/work"
            assert git(cwd, "rev-parse", "HEAD") == git(self.repo, "rev-parse", "refs/remotes/origin/main")
            assert Path(git(cwd, "rev-parse", "--path-format=absolute", "--git-common-dir")) == self.repo / ".git"
            assert git(cwd, "diff", "--name-only") == job["module"] + ".py"
            assert (self.repo / (job["module"] + ".py")).read_text() == job["broken"]
            assert (cwd / (job["module"] + ".py")).read_text() == job["fixed"]
            assert not (cwd / ".ai/work").exists()
            assert job["title"] in (folder / "plan.md").read_text()
            assert job["module"] in (folder / "tasks.md").read_text()
            assert "Passed" in (folder / "qa.md").read_text()
            result.append(trace)
        assert git(self.repo, "status", "--porcelain") == ""
        return result


def run(args, root):
    for name in ("symphony_project.py", "symphony_workspace.py"):
        if not (CONTROL / "scripts" / name).is_file():
            raise RuntimeError(f"Missing implementation: scripts/{name}")
    binary = CONTROL / "elixir/bin/symphony"
    if not binary.is_file():
        raise RuntimeError("Build the tested worktree first: cd elixir && mise exec -- mix build")

    binary_hash = hashlib.sha256(binary.read_bytes()).hexdigest()
    before = control_sample_footprint()
    namespace = root.name.rsplit("-", 1)[-1].replace("_", "x")
    with Tracker(namespace, args.stoppable) as tracker, contextlib.ExitStack() as cleanup:
        thread = threading.Thread(target=tracker.serve_forever, daemon=True)
        thread.start()
        cleanup.callback(tracker.shutdown)
        runtimes = [Runtime(root, tracker, project) for project in tracker.projects]
        install_worker(root, runtimes)
        for r in runtimes:
            cleanup.callback(r.stop)
            r.check()
            r.start()

        result = {"sample_root": str(root), "escript_sha256": binary_hash, "dashboards": {}, "deliveries": []}
        for r in runtimes:
            result["dashboards"][r.project["id"]] = r.url
            result["deliveries"].extend(r.evidence())
            try:
                http(r.url, "/api/operator/v1/status")
            except urllib.error.HTTPError as error:
                assert error.code == 404, "The operator API must be disabled until configured"
            else:
                raise AssertionError("The default fixture must keep its operator API disabled")
            counts = json.loads(http(r.url, "/api/v1/state"))["counts"]
            assert counts["running"] == counts["retrying"] == 0
            html = r.wait(lambda: http(r.url), "dashboard HTML")
            assert r.project["name"] in html, f"Wrong dashboard title: {r.url}"
            assert "Real-time workflow view" in html, f"Workflow is not the default: {r.url}"
            html = r.wait(lambda: http(r.url, "/legacy"), "legacy dashboard HTML")
            others = [other for other in runtimes if other is not r]
            for other in others:
                for job in other.project["jobs"]:
                    assert job["title"] not in html, "Dashboard includes a different project's issue"
            for job in r.project["jobs"]:
                assert job["title"] in html, "Dashboard omits a held issue"
        assert len({t["workspace"] for t in result["deliveries"]}) == len(result["deliveries"])
        assert len({t["artifact_folder"] for t in result["deliveries"]}) == len(result["deliveries"])
        assert len({t["workflow_id"] for t in result["deliveries"]}) == len(result["deliveries"])
        restarting = runtimes[1]
        before_restart = restarting.evidence()
        restarting.stop()
        with tracker.lock:
            before_poll = len(tracker.requests)
        restarting.start()

        def polled_after_restart():
            with tracker.lock:
                expected = {issue_uuid(restarting.project, j) for j in restarting.project["jobs"]}
                successful = [ids for p, op, ids in tracker.requests[before_poll:]
                              if p == restarting.project["id"] and op == "SymphonyLinearPoll" and set(ids) == expected]
                return len(successful) >= 2
        restarting.wait(polled_after_restart, "fresh polls with unchanged Todo issues")
        assert json.loads(http(restarting.url, "/api/v1/state"))["counts"]["running"] == 0
        assert restarting.evidence() == before_restart
        assert not tracker.errors, tracker.errors
        assert control_sample_footprint() == before, "Fixture wrote sample work into Symphony"
        result["restart"] = "Unchanged Todo issues stayed held with the same evidence and one run each."

        assert hashlib.sha256(binary.read_bytes()).hexdigest() == binary_hash, "Tested escript changed during the run"
        if args.stoppable:
            runtime = runtimes[1]
            job = runtime.project["stoppable"]
            job_id = issue_uuid(runtime.project, job)
            with tracker.lock:
                tracker.states[job_id] = "Todo"
            def can_stop():
                running = json.loads(http(runtime.url, "/api/v1/state"))["running"]
                return any(entry["issue_id"] == job_id for entry in running)
            runtime.wait(can_stop, "the manually stoppable sample turn")
            result["stoppable"] = {"dashboard": runtime.url, "identifier": job["identifier"], "title": job["title"]}
        if args.serve:
            write_json(root / "fixture-report.json", result)
            print(json.dumps(result, indent=2), flush=True)
            while True:
                for r in runtimes:
                    r.verify_alive()
                time.sleep(1)

        terminal = runtimes[0]
        job_id = issue_uuid(terminal.project, terminal.project["jobs"][0])
        terminal.stop()
        with tracker.lock:
            tracker.states[job_id] = "Done"
            cut = len(tracker.requests)
        terminal.start()

        def terminal_record_seen():
            with tracker.lock:
                return any(p == terminal.project["id"] and op == "SymphonyLinearPoll" and job_id in ids
                           for p, op, ids in tracker.requests[cut:])
        terminal.wait(terminal_record_seen, "terminal cleanup poll")
        trace = result["deliveries"][0]
        assert (Path(trace["workspace"]) / "stock.py").read_text() == terminal.project["jobs"][0]["fixed"]
        assert (Path(trace["artifact_folder"]) / "qa.md").exists()
        assert not tracker.errors, tracker.errors
        result["terminal"] = "Done issue retained its dirty linked worktree and registered QA."
        assert hashlib.sha256(binary.read_bytes()).hexdigest() == binary_hash
        write_json(root / "fixture-report.json", result)
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serve", action="store_true", help="keep dashboards available for real-browser review")
    parser.add_argument("--keep", action="store_true", help="retain the disposable repositories after exit")
    parser.add_argument("--stoppable", action="store_true", help="add a running Transit issue for the Stop current run control")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--native-delivery", action="store_true", help="verify two automatic merges, tracker completion and Telegram delivery")
    mode.add_argument("--coordinator", action="store_true", help="verify priority, dependencies and periodic pickup on an isolated board")
    mode.add_argument("--critical-workflows", action="store_true", help="check packaged operator actions in disposable projects")
    mode.add_argument("--codex-witness", action="store_true", help="confirm stage reports on a normal launch with Codex 0.169.0")
    args = parser.parse_args()
    if args.stoppable and not args.serve:
        parser.error("--stoppable requires --serve")
    if args.serve and (args.native_delivery or args.coordinator or args.critical_workflows or args.codex_witness):
        parser.error("--serve is available with the standard fixture")
    root = Path(tempfile.mkdtemp(prefix="symphony-project-e2e-")).resolve()
    print(f"Sample fixture: {root}", flush=True)
    def shutdown(_signum, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, shutdown)
    success = False
    try:
        if args.native_delivery:
            from native_delivery_fixture import exercise
            result = exercise(root)
        elif args.coordinator:
            from coordinator_queue import exercise
            result = exercise(root)
        elif args.critical_workflows:
            from critical_workflows import run_critical
            result = run_critical(root, capture=args.keep)
        elif args.codex_witness:
            from real_codex_witness import witness
            result = witness(root)
        else:
            result = run(args, root)
        print(json.dumps(result, indent=2), flush=True)
        success = True
    except KeyboardInterrupt:
        success = True
    finally:
        if success and not args.keep:
            # The whole tmpdir, including its initialized repositories and test edits, belongs to this invocation.
            shutil.rmtree(root)
        else:
            print(f"Retained sample fixture: {root}", flush=True)


if __name__ == "__main__":
    main()
