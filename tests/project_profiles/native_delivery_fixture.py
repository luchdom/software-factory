"""Verify two native deliveries with real Git, the packaged runtime and loopback services."""
from contextlib import ExitStack
from importlib.util import module_from_spec, spec_from_file_location
import os
from pathlib import Path
import shlex
import shutil
import threading
import uuid

from run import HERE, Runtime, Tracker, git, install_worker, issue_uuid, read_json, write_json
from telegram_fixture import Telegram
from tracker_fixture import DropResponse, state_value


class DeliveryTracker(Tracker):
    def delivery_issue(self, project, id):
        return {**self.issues[project["id"]][id], "state": state_value(project, self.states[id])}

    def respond(self, path, authorization, payload):
        project = self.authorize(path, authorization)
        query, args = payload["query"], payload["variables"]
        if "SymphonyBacklogReview(" in query:
            assert args == {"project": project["linear_project"], "after": None}
            return {"data": {"issues": {"nodes": [self.delivery_issue(project, id) for id in self.issues[project["id"]]],
                                        "pageInfo": {"hasNextPage": False}}}}
        if "SymphonyBacklogPromote(" in query or "SymphonyDeliveryDone(" in query:
            done = "SymphonyDeliveryDone(" in query
            to = "Done" if done else "Todo"
            id = args["id"]
            assert id in self.issues[project["id"]] and args["state"] == state_value(project, to)["id"]
            assert self.states[id] in (["Todo", "In Progress"] if done else ["Backlog"]), "Duplicate or stale write"
            self.states[id] = to
            self.effects.append((id, to))
            if done and sum(state == "Done" for _, state in self.effects) == 1:
                raise DropResponse  # Linear applied Done, but the response was lost.
            return {"data": {"issueUpdate": {"success": True}}}
        if "SymphonyBacklogDecision(" in query:
            assert "Highest-priority eligible Backlog issue" in args["body"]
            return {"data": {"commentCreate": {"success": True}}}
        if "SymphonyDeliveryIssue(" in query:
            return {"data": {"issue": self.delivery_issue(project, args["id"])}}
        return super().respond(path, authorization, payload)


def exercise(root):
    with ExitStack() as cleanup:
        tracker = cleanup.enter_context(DeliveryTracker(uuid.uuid4().hex[:10]))
        telegram = cleanup.enter_context(Telegram(["transit"]))
        for server in (tracker, telegram):
            threading.Thread(target=server.serve_forever, daemon=True).start()
            cleanup.callback(server.shutdown)
        project = next(p for p in tracker.projects if p["id"] == "transit")
        project["native_delivery"] = True
        first, second = project["jobs"]
        for task in project["jobs"]:
            task.update(protocol="native_delivery", requires_host=False)
        runtime = Runtime(root, tracker, project)
        cleanup.callback(runtime.stop)
        ids = [issue_uuid(project, task) for task in (first, second)]
        tracker.states.update(zip(ids, ("In Progress", "Backlog")))
        tracker.issues["transit"][ids[1]]["comments"]["nodes"] = []
        origin = "ssh://git@github-fixture.invalid/fixture/transit.git"
        git(runtime.repo, "remote", "set-url", "origin", origin)
        ssh = root / "fixture-ssh"
        ssh.write_text("#!/bin/sh\ncase \"$*\" in\n*git-upload-pack*) exec git-upload-pack " + shlex.quote(str(root / "transit.git")) +
                       ";;\n*git-receive-pack*) exec git-receive-pack " + shlex.quote(str(root / "transit.git")) + ";;\n*) exit 1;;\nesac\n")
        ssh.chmod(0o700)
        git(runtime.repo, "config", "core.sshCommand", str(ssh))
        git(runtime.repo, "config", "ssh.variant", "simple")
        bin_dir = root / "tools"
        bin_dir.mkdir()
        gh = bin_dir / "gh"
        shutil.copyfile(HERE / "native_gh_fixture.py", gh)
        gh.chmod(0o700)
        home = root / "codex-home"
        (home / "skills").mkdir(parents=True)
        installed = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex") / "skills" / "goal-to-delivery"
        shutil.copytree(installed.resolve(), home / "skills" / "goal-to-delivery", ignore=shutil.ignore_patterns("__pycache__"))
        runtime.env.update(CODEX_HOME=str(home), PATH=str(bin_dir) + os.pathsep + runtime.env["PATH"],
                           SYMPHONY_TEST_TELEGRAM_ENDPOINT=telegram.endpoint, SYMPHONY_TEST_TELEGRAM_STATE_ROOT=str(runtime.state.parent))
        intake = runtime.repo / ".ai/workflow.json"
        intake.parent.mkdir(exist_ok=True)
        product_settings = {"schemaVersion": 1, "repositoryKey": runtime.profile["repository_key"],
                            "linear": {"projectSlug": runtime.profile.pop("linear_project")}}
        def set_promotion(enabled):
            write_json(intake, {**product_settings, "symphony": {"promoteBacklog": enabled}})

        set_promotion(True)
        runtime.profile.update(origin=origin, workflow="software-factory-v1.md", intake_owner="symphony",
                               intake_settings=".ai/workflow.json", delivery_policy={"completion": "merge"},
                               automatic_verification={"stage": "qa", "steps": [
                                   {"label": "Check arrivals", "kind": "check", "argv": ["python3", "-B", "check_arrivals.py"]}]})
        write_json(runtime.path, runtime.profile)
        runtime.state.parent.mkdir(mode=0o700, parents=True)
        runtime.state.mkdir(mode=0o700)
        credentials = runtime.state / "telegram.json"
        chat = telegram.bots["transit"]["chat_id"]
        write_json(credentials, {"token": telegram.token("transit"), "username": "transit_fixture_bot", "chat_id": chat, "user_id": chat})
        credentials.chmod(0o600)
        install_worker(root, [runtime])
        worker = root / "codex-fixture"
        worker.rename(root / "codex-worker")
        worker.write_text("#!/bin/sh\necho start >> " + shlex.quote(str(root / "worker-starts")) +
                          "\nexec " + shlex.quote(str(root / "codex-worker")) + ' "$@"\n')
        worker.chmod(0o700)
        shutil.copyfile(HERE / "native_receipts.py", root / "native_receipts.py")
        pending = root / "ci-pending"
        pending.touch()
        preparing = root / "prepare-pending"
        preparing.touch()
        writing_commit = root / "preparing-checked-commit"
        real_git = shutil.which("git", path=runtime.env["PATH"])
        git_wrapper = bin_dir / "git"
        git_wrapper.write_text(
            '#!/bin/sh\n'
            'case " $* " in\n'
            f'*" commit-tree "*) if [ -f {shlex.quote(str(preparing))} ]; then\n'
            f'    touch {shlex.quote(str(writing_commit))}\n'
            f'    while [ -f {shlex.quote(str(preparing))} ]; do sleep 0.25; done\n'
            '  fi ;;\n'
            'esac\n'
            f'exec {shlex.quote(real_git)} "$@"\n'
        )
        git_wrapper.chmod(0o700)

        runtime.start()
        def polls():
            return sum(req[1] == "SymphonyCoordinatorQueue" for req in tracker.requests)
        runtime.wait(lambda: polls() >= 3, "three idle polls with a started issue")
        assert not (root / "worker-starts").exists()
        with tracker.lock:
            tracker.states[ids[0]] = "Todo"
        runtime.wait(writing_commit.exists, "first approved handoff enters prepare")
        runtime.stop()
        controls = runtime.state / "operator-state.json"
        state = read_json(controls)
        sealed = state["holds"][ids[0]]["delivery"]
        assert sealed["phase"] == "prepare" and sealed["receipt"]["status"] == "passed", sealed["phase"]
        spec = spec_from_file_location("fixture_project_launcher", runtime.launcher)
        launcher = module_from_spec(spec)
        spec.loader.exec_module(launcher)
        previous = launcher.load_profile(runtime.path, None, runtime.env)[0]["compatible_workflow_digests"]
        sealed["digest"] = previous[-1]  # The original profile opted in without the dedicated file.
        write_json(controls, state)
        intake.unlink()
        preparing.unlink()
        runtime.start()
        prs = root / "fixture-prs.json"
        runtime.wait(lambda: prs.is_file(), "first signed-off pull request")
        assert (root / "worker-starts").read_text().splitlines() == ["start"]
        assert tracker.states[ids[0]] != "Done" and tracker.states[ids[1]] == "Backlog"
        notices = lambda: [m["text"] for m in telegram.messages("transit") if " completed\n" in m["text"]]
        assert not notices()
        runtime.stop()
        pending.unlink()
        runtime.start()
        runtime.wait(lambda: len(notices()) == 1, "already reserved delivery completes after restart with missing settings")
        assert tracker.effects == [(ids[0], "Done")] and (root / "worker-starts").read_text().splitlines() == ["start"]
        set_promotion(False)
        before = polls()
        runtime.wait(lambda: polls() >= before + 3, "three idle polls with promotion off")
        assert tracker.effects == [(ids[0], "Done")] and tracker.states[ids[1]] == "Backlog", tracker.effects
        assert (root / "worker-starts").read_text().splitlines() == ["start"]
        set_promotion(True)
        runtime.wait(lambda: len(notices()) == 2, "two confirmed merge and Done messages", timeout=90)
        assert tracker.effects == [(ids[0], "Done"), (ids[1], "Todo"), (ids[1], "Done")], tracker.effects
        first_pr, second_pr = read_json(prs)
        second_worktree = next((runtime.repo / ".ai/worktrees").glob("*-saas-90043"))
        assert git(second_worktree, "rev-parse", "HEAD") == first_pr["headRefOid"]
        assert git(runtime.repo, "ls-remote", "origin", "refs/heads/main").split()[0] == second_pr["headRefOid"]
        assert (second_worktree / "arrivals.py").read_text() == first["fixed"]
        assert all(task["identifier"] in msg and pr["url"] in msg for task, msg, pr in zip((first, second), notices(), (first_pr, second_pr)))
        runtime.stop()
        runtime.start()
        before = polls()
        runtime.wait(lambda: polls() >= before + 4, "empty queue polls after restart")
        assert len(notices()) == 2 and len((root / "worker-starts").read_text().splitlines()) == 2
        assert not tracker.errors and not telegram.errors, (tracker.errors, telegram.errors)
        return {"idle_worker_starts": 0, "issues_delivered": 2, "total_worker_starts": 2,
                "promotion_off_polls": 3, "promoted_after_live_toggle": True,
                "pull_requests_merged": 2, "telegram_completions": 2, "second_base_equals_first_merge": True,
                "recovery": "legacy approved handoff, pending PR across restart, lost Done response, no duplicate notifications"}
