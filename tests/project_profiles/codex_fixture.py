#!/usr/bin/env python3
"""Respond to Codex app-server JSONL in the disposable Git projects created by run.py."""

import json
import os
import subprocess
import sys
import time
import traceback
import uuid
from pathlib import Path

from critical_protocol import Protocol, Turn, emit, thread_value, turn_value


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def emit_message(thread_id, turn_id, text, *, finished):
    lifecycle, at = ("completed", "completedAtMs") if finished else ("started", "startedAtMs")
    emit({"method": f"item/{lifecycle}",
          "params": {"threadId": thread_id, "turnId": turn_id, at: int(time.time() * 1000),
                     "item": {"id": str(uuid.uuid4()), "type": "agentMessage", "text": text}}})


def project_at_workspace(projects):
    workspace = Path.cwd().resolve()
    repo = Path(git("rev-parse", "--path-format=absolute", "--git-common-dir")).resolve().parent
    project = next((p for p in projects if Path(p["repository"]) == repo or
                    (p.get("raw_workspace") and workspace.is_relative_to(p["raw_workspace"]))), None)
    assert project is not None, "The test worker must run in a registered fixture workspace"
    return workspace, project


def implement(params, session, project, job, workspace):
    repo = Path(project["repository"])
    assert workspace == Path(session["cwd"]) == Path(params["cwd"])
    if project.get("raw_workspace"):
        assert workspace.parent == Path(project["raw_workspace"])
        assert git("rev-parse", "--show-toplevel") == str(workspace)
        return True
    assert workspace.parent == repo / ".ai" / "worktrees"
    assert git("rev-parse", "--show-toplevel") == str(workspace)
    assert session["sandbox"] == "workspace-write"
    assert all(tool["name"] != "linear_graphql" for tool in session["dynamicTools"])
    assert "LINEAR_API_KEY" not in os.environ
    assert "SYMPHONY_OPERATOR_READ_TOKEN" not in os.environ and "SYMPHONY_OPERATOR_WRITE_TOKEN" not in os.environ
    policy = params["sandboxPolicy"]
    assert policy["type"] == "workspaceWrite"
    roots = [Path(p) for p in policy["writableRoots"]]
    assert len(roots) == 2 and workspace in roots
    folder = next(p for p in roots if p != workspace)
    assert folder == folder.resolve() and folder.parent == repo / ".ai" / "work"
    assert folder.is_dir() and (folder / "workflow.json").is_file()
    descriptor = json.loads((folder / "workflow.json").read_text())
    assert descriptor["repositoryRoot"] == str(repo)
    if job["identifier"].startswith("SAAS-"):
        assert descriptor["tracking"] == {"provider": "linear", "externalId": job["identifier"]}
    prompt = params["input"][0]["text"]
    for required in (project["name"], str(workspace), str(folder), descriptor["workflowId"], job["identifier"]):
        assert required in prompt, f"Rendered prompt omits {required}"
    module = job["module"]
    check = [sys.executable, "-B", f"check_{module}.py"]
    (folder / "plan.md").write_text(f"# {job['title']}\n\nChange `{module}.py` in the issue worktree.\n")
    if job.get("stoppable"):
        if project.get("capture_worker_pid"):
            (folder / "worker.pid").write_text(str(os.getpid()))
        return False  # Keep this real session open until the operator stops it.
    (folder / "tasks.md").write_text(f"# Tasks\n\n- Correct the calculation in `{module}.py`.\n- Run `check_{module}.py`.\n")
    path = workspace / f"{module}.py"
    assert path.read_text() in (job["broken"], job["fixed"])
    path.write_text(job["fixed"])
    subprocess.run(check, cwd=workspace, capture_output=True, check=True)
    (folder / "qa.md").write_text(f"# QA\n\nPassed `check_{module}.py` in the registered worktree.\n")
    report = dict(workspace=str(workspace), artifact_folder=str(folder), workflow_id=descriptor["workflowId"],
                  issue_id=job["uuid"], branch=git("branch", "--show-current"),
                  tests=job["cases"], project=project["id"])
    # The harness reads this trace from the same worker-writable evidence directory.
    evidence = folder / "fixture-turns.jsonl"
    first_attempt = not evidence.exists()
    with evidence.open("a") as trace:
        trace.write(json.dumps(report) + "\n")
    gate = project.get("completion_gate") if first_attempt else project.get("retry_completion_gate")
    if gate:
        deadline = time.monotonic() + 30
        while not Path(gate).exists():
            assert time.monotonic() < deadline, "Manager fixture did not release the active sample turn"
            time.sleep(0.05)
        if first_attempt and project.get("retry_completion_gate"):
            raise RuntimeError("Fixture needs one retry during project handoff")
    return True


def main():
    assert sys.argv[1:] == ["app-server"], "Expected app-server mode"
    manifest = Path(__file__).resolve().with_name("fixture-projects.json")
    projects = json.loads(manifest.read_text())
    workspace, project = project_at_workspace(projects)
    protocol = Protocol()
    thread_id = str(uuid.uuid4()) if project.get("native_delivery") else "fixture-" + uuid.uuid4().hex
    session = None
    while request := protocol.await_message():
        method = request.get("method")
        params = request.get("params", {})
        if method == "initialized":
            continue
        if method == "initialize":
            version = "0.169.0" if project.get("protocol_capable", True) else "0.150.0"
            ua = f"symphony-orchestrator/{version} (fixture)"
            result = {"userAgent": ua, "codexHome": str(Path.home() / ".codex"), "platformFamily": "unix", "platformOs": sys.platform}
        elif method == "config/read":
            # A configured external provider exercises the worker's plugin-disabling code.
            result = {"config": {"mcp_servers": {"example": {"enabled": True}}, "plugins": {}}}
        elif method == "thread/start":
            session = params
            if not project.get("raw_workspace"):
                assert session["config"]["mcp_servers"]["example"]["enabled"] is False
            if project.get("protocol_capable") is False:
                assert all(tool["name"] != "symphony_report" for tool in session["dynamicTools"])
            sandbox = {"workspace-write": "workspaceWrite", "read-only": "readOnly",
                       "danger-full-access": "dangerFullAccess"}[params["sandbox"]]
            result = {"thread": thread_value(thread_id), "model": "fixture", "modelProvider": "openai",
                      "cwd": str(workspace), "approvalPolicy": params["approvalPolicy"], "approvalsReviewer": "user",
                      "sandbox": {"type": sandbox}}
        elif method == "mcpServerStatus/list":
            result = {"data": [], "nextCursor": None}
        elif method == "turn/start":
            turn = uuid.uuid4().hex
            emit({"id": request["id"], "result": {"turn": turn_value(turn, "inProgress")}})
            try:
                job = next(j for j in project["jobs"] if params["title"] == f"{j['identifier']}: {j['title']}")
                completed = implement(params, session, project, job, workspace)
                if job.get("protocol"):
                    prompt = params["input"][0]["text"]
                    assert "symphony_report" in prompt and any(tool["name"] == "symphony_report" for tool in session["dynamicTools"])
                    turn_fixture = Turn(protocol, project, job, thread_id, turn, prompt, manifest.parent)
                    scenario = job["protocol"]
                    if scenario == "native_delivery":
                        from native_receipts import reviews_for_turn
                        reviews_for_turn(turn_fixture, manifest.parent)
                    elif scenario == "workflow":
                        turn_fixture.workflow()
                    elif scenario == "automatic":
                        turn_fixture.automatic_verification()
                    elif scenario == "complete":
                        turn_fixture.complete_counter()
                    else:
                        turn_fixture.owner(scenario)
            except Exception as error:
                emit({"method": "turn/failed", "params": {"threadId": thread_id, "turnId": turn,
                      "error": {"message": f"{type(error).__name__} at fixture line {traceback.extract_tb(error.__traceback__)[-1].lineno}: {error}"}}})
                raise
            if not completed:
                emit_message(thread_id, turn, "Checking the transit timetable.", finished=False)
                continue
            emit_message(thread_id, turn, "Product check passed. Delivery records saved.", finished=True)
            emit({"method": "turn/completed", "params": {"threadId": thread_id, "turn": turn_value(turn, "completed")}})
            continue
        elif method == "turn/interrupt":
            result = {}
        else:
            raise RuntimeError(f"Unexpected app-server request {method}")
        emit({"id": request["id"], "result": result})


if __name__ == "__main__":
    main()
