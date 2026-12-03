"""Verify registration and reporting through the shipping coordinator prompt."""

import hashlib
import os
import re
import shutil
import subprocess
import threading
import time
from datetime import datetime
from pathlib import Path

from run import Runtime, pin_package, read_json, write_json
from tracker_fixture import Tracker, issue_uuid


def witness(root):
    codex = shutil.which("codex")
    if not codex:
        raise RuntimeError("Codex 0.169.0 must be available as codex on PATH")
    version = subprocess.check_output([codex, "--version"], text=True).strip()
    if version != "codex-cli 0.169.0":
        raise RuntimeError(f"Expected supported Codex 0.169.0, got {version}")
    shipping = pin_package(root)
    binary_hash = hashlib.sha256((shipping / "elixir/bin/symphony").read_bytes()).hexdigest()
    codex_home = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex")).expanduser().resolve()
    isolated = root / "coordinator-home"
    isolated.mkdir(mode=0o700)
    auth = isolated / "auth.json"
    # Use the existing login without exporting or copying secrets. Codex's
    # transcript and any refreshed login file are confined to this directory.
    if (codex_home / "auth.json").is_file():
        auth.symlink_to(codex_home / "auth.json")
    skills = isolated / "skills"
    skills.symlink_to(codex_home / "skills", target_is_directory=True)
    agents = isolated / "agents"
    agents.mkdir()
    (agents / "planner.toml").write_text(
        'name = "planner"\ndescription = "Plan the stock calculation fix."\n'
        'developer_instructions = "Inspect stock.py and check_stock.py. Report the change and check to your coordinator. Keep the checkout read-only."\n',
        encoding="utf-8",
    )
    try:
        return packaged_witness(root, codex, version, binary_hash, isolated, shipping)
    finally:
        auth.unlink(missing_ok=True)
        skills.unlink(missing_ok=True)
        shutil.rmtree(isolated)


def packaged_witness(root, codex, version, binary_hash, isolated, shipping):
    namespace = root.name.rsplit("-", 1)[-1].replace("_", "x")
    with Tracker(namespace) as tracker:
        project = tracker.projects[0]
        job_id = issue_uuid(project, project["jobs"][0])
        tracker.issues[project["id"]][job_id]["description"] = (
            "The stock calculator returns zero even when available inventory is below the minimum. "
            "During Planning, spawn one native planner agent to inspect the local calculation and product check. "
            "Wait for the planner to finish. Give that same planner a second turn with followup_task to confirm "
            "the check command. Wait for its second result, then save a short plan.md in the registered artifact "
            "folder that names the file to change, describes the fix, and names the check to run. The deliverable ends with the saved plan. "
            "Keep all work in the assigned disposable checkout and artifact folder."
        )
        runtime = Runtime(root, tracker, project)
        runtime.launcher = shipping / "scripts/symphony_project.py"
        runtime.env.pop("SYMPHONY_TEST_CODEX")
        runtime.env["CODEX_HOME"] = str(isolated)
        assert Path(shutil.which("codex", path=runtime.env["PATH"])) == Path(codex)
        login = subprocess.run([codex, "login", "status"], env=runtime.env, capture_output=True, timeout=10)
        if login.returncode != 0:
            raise RuntimeError("The local Codex login could not be used by the disposable coordinator")
        threading.Thread(target=tracker.serve_forever, daemon=True).start()
        try:
            runtime.check()
            runtime.start()
            run, workflow_version, occurrence, planner, observed_states = wait_for_report(runtime, job_id)
            assert not tracker.errors and not tracker.effects
            [plan] = runtime.repo.glob(".ai/work/*/plan.md")
            descriptor = read_json(plan.with_name("workflow.json"))
            assert descriptor["repositoryRoot"] == str(runtime.repo)
            assert plan.is_file() and not plan.is_symlink()
            plan_text = plan.read_text(encoding="utf-8")
            assert "stock.py" in plan_text and "check_stock.py" in plan_text, "The registered plan lacks the change or check"
            assert plan.stat().st_mtime <= datetime.fromisoformat(occurrence["finished_at"]).timestamp()
            coordinator = run["workflow"]["coordinator_id"]
            session = run.get("session_id") or ""
            assert session.startswith(coordinator + "-"), "Missing AppServer root and turn binding"
            turn = session.removeprefix(coordinator + "-")
            assert re.fullmatch(r"[A-Za-z0-9_-]+", turn)
            accepted = [event["title"] for event in run["events"]
                        if event["title"] in {"Workflow reporting bound", "Stage entered", "Stage completed"}]
            assert accepted == ["Stage completed", "Stage entered", "Workflow reporting bound"]
            assert hashlib.sha256((shipping / "elixir/bin/symphony").read_bytes()).hexdigest() == binary_hash
            result = {
                "escript_sha256": binary_hash,
                "codex_cli": version,
                "app_server": {"transport": "local stdio", "root_thread_id": coordinator, "turn_id": turn},
                "profile_id": runtime.profile["id"], "issue_id": job_id, "attempt_id": run["id"],
                "workflow_version": workflow_version, "occurrence": occurrence, "host_events": list(reversed(accepted)),
                "specialist": planner,
                "observed_specialist_states": observed_states,
                "registered_workflow_id": descriptor["workflowId"], "plan_sha256": hashlib.sha256(plan.read_bytes()).hexdigest(),
            }
            write_json(root / "codex-witness.json", result)
            return result
        finally:
            runtime.stop()
            tracker.shutdown()


def wait_for_report(runtime, job_id):
    deadline = time.monotonic() + 180
    states_by_agent = {}
    while time.monotonic() < deadline:
        runtime.verify_alive()
        for path in (runtime.state / "history").glob("*.json"):
            run = read_json(path)
            if run["issue_id"] != job_id:
                continue
            workflow = run.get("workflow") or {}
            planner = None
            for agent in workflow.get("agents", []):
                if agent["role"] != "planner" or agent["parent_id"] != workflow.get("coordinator_id"):
                    continue
                states = states_by_agent.setdefault((run["id"], agent["id"]), [])
                if agent["status"] in ("working", "completed") and states[-1:] != [agent["status"]]:
                    states.append(agent["status"])
                if states[-3:] == ["completed", "working", "completed"]:
                    planner = agent
                    break
            for occurrence in workflow.get("occurrences", []):
                if (workflow.get("version") == 1 and occurrence["stage_id"] == "plan" and
                        occurrence["outcome"] == "completed" and occurrence["entered_at"] and occurrence["finished_at"]):
                    fields = {key: occurrence[key] for key in ("id", "stage_id", "outcome", "entered_at", "finished_at")}
                    if planner and run.get("session_id") and any(event["title"] == "Stage completed" for event in run["events"]):
                        return run, workflow["version"], fields, planner, states_by_agent[(run["id"], planner["id"])]
            if run["status"] != "running":
                events = [event["title"] for event in run["events"] if event["title"].startswith(("Workflow", "Stage"))]
                raise AssertionError(f"Coordinator attempt ended as {run['status']}, planner states={list(states_by_agent.values())}, reporting events={events}")
        time.sleep(0.2)
    raise AssertionError(f"No completed Planning occurrence with a verified follow-up turn. Planner states={list(states_by_agent.values())}")
