"""Exercise manual and periodic pickup against a disposable Linear board and Codex worker."""

import json
import os
import secrets
import signal
import subprocess
import threading
import uuid

from critical_workflows import request
from run import Runtime, Tracker, http, install_worker, issue_uuid, read_json, write_json


def exercise(root):
    with Tracker(uuid.uuid4().hex[:10], include_stoppable=True) as tracker:
        thread = threading.Thread(target=tracker.serve_forever, daemon=True)
        thread.start()
        project = next(p for p in tracker.projects if p["id"] == "transit")
        runtime = Runtime(root, tracker, project)
        runtime.profile.update(workflow="software-factory-v1.md", intake_owner="symphony", poll_interval_seconds=1)
        write_json(runtime.path, runtime.profile)
        runtime.env.pop("SYMPHONY_TEST_POLL_INTERVAL_MS")
        runtime.env.update(SYMPHONY_OPERATOR_READ_TOKEN=secrets.token_urlsafe(32),
                           SYMPHONY_OPERATOR_WRITE_TOKEN=secrets.token_urlsafe(32))
        runtime.state.parent.mkdir(mode=0o700, parents=True)
        runtime.state.mkdir(mode=0o700)
        controls = runtime.state / "operator-state.json"
        write_json(controls, {"paused": True, "holds": {}, "instructions": {}})
        controls.chmod(0o600)
        project["capture_worker_pid"] = True
        install_worker(root, [runtime])
        rows = tracker.issues[project["id"]]
        urgent, other = [issue_uuid(project, job) for job in project["jobs"]]
        foreign = issue_uuid(project, project["stoppable"])

        def cli(command):
            result = subprocess.run(runtime.command(command), env=runtime.env, text=True, capture_output=True, timeout=15)
            assert result.returncode == 0, result.stderr
            return json.loads(result.stdout)

        def start():
            runtime.start()
            runtime.wait(lambda: http(runtime.url, "/api/v1/state"), "isolated native runtime")

        try:
            rows[urgent]["priority"], rows[other]["priority"] = 1, 3
            tracker.states[foreign] = "In Progress"
            start()
            assert cli("next")["status"] == "busy"
            assert cli("pickup")["status"] == "paused"
            with tracker.lock:
                tracker.states[foreign] = "Backlog"
                rows[urgent]["inverseRelations"]["nodes"] = [{"type": "blocks", "issue": {
                    "id": foreign, "identifier": project["stoppable"]["identifier"], "state": {"type": "unstarted", "name": "Todo"}}}]
            preview = cli("next")
            assert preview["issue"]["id"] == other and preview["intake_paused"] and preview["poll_interval_ms"] == 1000, preview
            with tracker.lock:
                rows[urgent]["inverseRelations"]["nodes"] = []
                rows[urgent]["inverseRelations"]["pageInfo"] = {"hasNextPage": True}
            assert cli("next")["issue"]["id"] == other
            with tracker.lock:
                rows[urgent]["inverseRelations"]["pageInfo"] = {"hasNextPage": False}
            assert cli("next")["issue"]["id"] == urgent
            assert not list((runtime.repo / ".ai/work").glob("*/fixture-turns.jsonl"))
            runtime.stop()

            # Fixtures edit their own durable controls only while their process is stopped.
            state = read_json(controls)
            state["paused"] = False
            write_json(controls, state)
            runtime.profile["poll_interval_seconds"] = 300
            write_json(runtime.path, runtime.profile)
            with tracker.lock:
                tracker.states[foreign] = "In Progress"
            start()
            wait = cli("pickup")
            assert wait["status"] == "busy" and wait["poll_interval_ms"] == 300_000, wait
            with tracker.lock:
                tracker.states[foreign] = "Backlog"
                tracker.start_after_next_queue_read = foreign
            changed = cli("pickup")
            assert changed["status"] == "changed", changed
            assert not list((runtime.repo / ".ai/work").glob("*/fixture-turns.jsonl"))
            with tracker.lock:
                tracker.states[foreign] = "Backlog"
            outcome = cli("pickup")
            assert outcome["status"] == "picked_up" and outcome["issue"]["id"] == urgent, outcome

            def first_finished():
                hold = read_json(controls)["holds"].get(urgent, {})
                return hold.get("reason") == "awaiting_review" and not hold.get("recovered")

            runtime.wait(first_finished, "reviewed manual pickup")
            assert cli("next")["issue"]["id"] == other
            runtime.stop()
            runtime.profile["poll_interval_seconds"] = 1
            write_json(runtime.path, runtime.profile)
            start()
            runtime.evidence()
            assert cli("next")["status"] == "empty"
            holds = read_json(controls)["holds"]
            assert holds[urgent]["held_at"] < holds[other]["held_at"]
            runtime.stop()
            saved = read_json(controls)
            del saved["holds"][urgent]["review_state"]
            write_json(controls, saved)
            with tracker.lock:
                tracker.states[urgent] = "Done"
            start()
            assert cli("pickup")["status"] == "empty"
            runtime.evidence()
            exercise_recovery(runtime, controls, tracker, foreign, other)
            assert not tracker.errors, tracker.errors
            return {"board": project["name"], "first": rows[urgent]["identifier"], "second": rows[other]["identifier"],
                    "checks": ["active issue", "paused intake", "blocked and incomplete dependencies", "read-only preview",
                               "new assignment between reads", "manual pickup", "periodic pickup",
                               "legacy reviewed issue confirmed Done", "restart without duplicate dispatch",
                               "active retry with missing settings", "operator requeue survives restart",
                               "terminal issue clears saved requeue"]}
        finally:
            runtime.stop()
            tracker.shutdown()
            thread.join(5)



def exercise_recovery(runtime, controls, tracker, issue_id, previous):
    """Retry and requeue one bound assignment using the real scheduler and operator API."""
    api = "/api/operator/v1"
    read_headers = {"Authorization": "Bearer " + runtime.env["SYMPHONY_OPERATOR_READ_TOKEN"]}
    write_headers = {"Authorization": "Bearer " + runtime.env["SYMPHONY_OPERATOR_WRITE_TOKEN"]}

    def status():
        code, payload = request(runtime, api + "/status?issue_id=" + issue_id, headers=read_headers)
        return payload if code == 200 else {}

    def operation(kind, target):
        address = status()["scope"]
        operation_id = "qa-" + uuid.uuid4().hex
        code, payload = request(runtime, api + "/operations", headers=write_headers,
                                body={"operation_id": operation_id, "scope": address, "action": kind, "target": target})
        assert code == 202, payload

        def finished():
            code, receipt = request(runtime, api + "/operations/" + operation_id, headers=read_headers)
            return receipt if code == 200 and receipt["status"] != "pending" else None

        outcome = runtime.wait(finished, kind)
        assert outcome["status"] == "applied", outcome

    def worker_after(previous_pid, previous_attempt):
        paths = list((runtime.repo / ".ai/work").glob("*/worker.pid"))
        runs = status().get("running", [])
        if len(paths) == 1 and len(runs) == 1:
            raw = paths[0].read_text()
            if raw.isnumeric() and int(raw) != previous_pid and runs[0]["attempt_id"] != previous_attempt:
                return (int(raw), runs[0]["attempt_id"])

    with tracker.lock:
        tracker.states[previous] = "Done"
        tracker.states[issue_id] = "Todo"
    pid, attempt = runtime.wait(lambda: worker_after(None, None), "owned stoppable issue starts")
    with tracker.lock:
        tracker.states[issue_id] = "In Progress"
        revision = tracker.next_revision()
        tracker.issues[runtime.project["id"]][issue_id]["updatedAt"] = revision
    (runtime.repo / ".ai/workflow.json").unlink()
    os.kill(pid, signal.SIGTERM)
    retry_pid, retry_attempt = runtime.wait(lambda: worker_after(pid, attempt), "active issue retries with settings missing")

    def fresh_issue():
        return next((issue for issue in status().get("issues", []) if issue["revision"] == revision), None)

    def stop_and_requeue(attempt_id):
        operation("stop_attempt", {"issue_id": issue_id, "attempt_id": attempt_id})
        hold = runtime.wait(lambda: next(iter(status().get("holds", [])), None), "stopped operator hold")
        issue = runtime.wait(fresh_issue, "fresh board revision")
        operation("requeue_hold", {"issue_id": issue_id, "revision": issue["revision"], "hold_id": hold["hold_id"]})
        saved = read_json(controls)["holds"][issue_id]
        assert saved["reason"] == "resume_queued" and saved["revision"] == revision

    stop_and_requeue(retry_attempt)
    runtime.stop()
    runtime.start()
    runtime.wait(fresh_issue, "restarted native project loads the saved board with settings missing")
    assert read_json(controls)["holds"][issue_id]["reason"] == "resume_queued"
    operation("resume_intake", {})
    resumed_pid, resumed_attempt = runtime.wait(
        lambda: worker_after(retry_pid, retry_attempt), "operator-authorized issue resumes after restart")
    assert tracker.states[issue_id] == "In Progress"

    stop_and_requeue(resumed_attempt)
    with tracker.lock:
        tracker.states[issue_id] = "Done"
        tracker.issues[runtime.project["id"]][issue_id]["updatedAt"] = tracker.next_revision()
    runtime.wait(lambda: issue_id not in read_json(controls)["holds"], "terminal issue clears the requeue in durable state")
    with tracker.lock:
        tracker.states[issue_id] = "Todo"
        revision = tracker.next_revision()
        tracker.issues[runtime.project["id"]][issue_id]["updatedAt"] = revision
    runtime.wait(fresh_issue, "reopened issue appears as a new Todo")
    operation("resume_intake", {})
    assert not status()["running"] and worker_after(resumed_pid, resumed_attempt) is None
    assert not (runtime.repo / ".ai/workflow.json").exists()
