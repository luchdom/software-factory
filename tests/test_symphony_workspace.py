"""Host lifecycle regression tests with real repositories and the installed delivery registry."""

from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/symphony_workspace.py"
SPEC = importlib.util.spec_from_file_location("symphony_workspace_host", SCRIPT)
host = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(host)


def git(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), *map(str, args)], text=True, stderr=subprocess.PIPE).strip()


class WorkspaceTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
                    "LUCHDOM_DELIVERY_STATE_HOME": str(self.root / "delivery-registry"),
                    "PYTHONDONTWRITEBYTECODE": "1"}
        self.issue = {"id": str(uuid.uuid4()), "identifier": "ENG-42", "state": "Todo", "title": "Edit price / tax display"}
        self.project = self.make_project("alpha")

    def make_project(self, name):
        origin = self.root / f"{name}.git"
        repo = self.root / name
        git(self.root, "init", "--bare", "-b", "main", origin)
        git(self.root, "clone", origin, repo)
        (repo / ".gitignore").write_text("/.ai/work/\n/.ai/worktrees/\n")
        (repo / "product.txt").write_text(name)
        git(repo, "add", ".")
        git(repo, "-c", "user.name=Symphony QA", "-c", "user.email=qa@example.invalid", "commit", "-m", "Product fixture")
        git(repo, "push", "origin", "main")
        return {"id": name, "name": name.title(), "repository_key": name, "repository": str(repo),
                "origin": str(origin), "base_branch": "main", "linear_project": name + "-board",
                "state_root": str(self.root / "state" / name)}

    def call(self, action="prepare", *, issue=None, project=None, ok=True, status=None):
        result = subprocess.run([sys.executable, "-B", str(SCRIPT), action, json.dumps(project or self.project),
                                 json.dumps(issue or self.issue)], env=self.env, text=True, capture_output=True, timeout=30)
        if ok:
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)
        if status is not None:
            self.assertEqual(result.returncode, status, result.stderr)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        return result.stderr

    def test_registered_product_worktrees_and_artifacts_survive_dirty_retries(self):
        projects = [self.project, self.make_project("beta")]
        receipts = []
        for project in projects:
            repo = Path(project["repository"])
            issue = {**self.issue, "id": str(uuid.uuid4())}
            receipt = self.call(project=project, issue=issue)
            receipts.append(receipt)
            worktree, artifacts = Path(receipt["workspace"]), Path(receipt["artifact_folder"])
            self.assertEqual(worktree.parent, repo / ".ai/worktrees")
            self.assertEqual(artifacts.parent, repo / ".ai/work")
            self.assertTrue((worktree / ".git").is_file())
            self.assertEqual(git(worktree, "rev-parse", "--path-format=absolute", "--git-common-dir"), str(repo / ".git"))
            self.assertEqual(git(worktree, "branch", "--show-current"), receipt["branch"])
            self.assertEqual(receipt["issue_id"], issue["id"])
            descriptor = json.loads((artifacts / "workflow.json").read_text())
            self.assertEqual(descriptor["workflowId"], receipt["workflow_id"])
            self.assertEqual(descriptor["repositoryRoot"], str(repo))
            (worktree / "product.txt").write_text("issue edit for " + project["id"])
            (artifacts / "plan.md").write_text("Change product.txt and verify it in this worktree.")
            resumed = self.call(project=project, issue={**issue, "title": "Revised title", "state": "In Progress"})
            self.assertEqual(resumed, receipt)
            self.assertEqual(self.call("inspect", project=project, issue={"identifier": issue["identifier"]}), receipt)
            self.assertEqual((repo / "product.txt").read_text(), project["id"])
            self.assertEqual(git(repo, "status", "--porcelain"), "")
            self.assertTrue((artifacts / "plan.md").exists())
        self.assertNotEqual(receipts[0]["workflow_id"], receipts[1]["workflow_id"])
        self.assertNotEqual(receipts[0]["workspace"], receipts[1]["workspace"])

    def test_same_task_concurrently_gets_one_native_linear_registration(self):
        issue = {**self.issue, "identifier": "SAAS-90042"}
        with ThreadPoolExecutor(max_workers=4) as pool:
            receipts = list(pool.map(lambda _: self.call(issue=issue), range(4)))
        self.assertTrue(all(receipt == receipts[0] for receipt in receipts))
        folder = Path(receipts[0]["artifact_folder"])
        self.assertEqual(len(list(folder.parent.iterdir())), 1)
        descriptor = json.loads((folder / "workflow.json").read_text())
        self.assertEqual(descriptor["tracking"], {"provider": "linear", "externalId": "SAAS-90042"})
        self.assertEqual(descriptor["workSource"], "linear")

    def test_configured_ready_state_controls_new_work_but_allows_a_registered_retry(self):
        self.project["delivery_policy"] = {"states": {"todo": "Ready for development"}}
        self.assertIn("eligible Ready for development issue", self.call(ok=False))
        self.assertFalse((Path(self.project["repository"]) / ".ai/worktrees").exists())
        receipt = self.call(issue={**self.issue, "state": "Ready for development"})
        self.assertEqual(self.call(issue={**self.issue, "state": "Implementation"}), receipt)

    def test_refuses_foreign_issue_board_origin_and_mutated_policy(self):
        receipt = self.call()
        foreign = {**self.issue, "id": str(uuid.uuid4())}
        self.assertIn("UUID", self.call("inspect", issue=foreign, ok=False))
        self.call(issue={**self.issue, "identifier": "ENG-43"}, ok=False)
        self.call(project={**self.project, "linear_project": "foreign"}, ok=False)
        self.call(project={**self.project, "origin": str(self.root / "foreign.git")}, ok=False)
        descriptor = Path(receipt["artifact_folder"]) / "workflow.json"
        copy = json.loads(descriptor.read_text())
        copy["completionBoundary"] = "merge"
        descriptor.write_text(json.dumps(copy))
        self.call("inspect", ok=False)
        self.call(ok=False)
        self.assertTrue((Path(receipt["workspace"]) / "product.txt").is_file())

    def test_missing_inspect_and_unowned_active_issue_do_not_allocate(self):
        self.call("inspect", ok=False, status=1)
        self.call("inspect-recovery", ok=False, status=3)
        self.call("inspect-recovery", issue={"identifier": self.issue["identifier"]}, ok=False, status=1)
        self.call("inspect-recovery", project={**self.project, "origin": str(self.root / "foreign.git")}, ok=False, status=1)
        self.assertFalse(Path(self.project["state_root"]).exists())
        self.assertFalse(Path(self.env["LUCHDOM_DELIVERY_STATE_HOME"]).exists())
        self.call(issue={**self.issue, "state": "In Progress"}, ok=False)
        self.assertFalse((Path(self.project["repository"]) / ".ai/work").exists())
        self.assertFalse((Path(self.project["repository"]) / ".ai/worktrees").exists())

    def test_path_branch_and_symlink_collisions_leave_existing_objects_intact(self):
        repo = Path(self.project["repository"])
        expected = repo / ".ai/worktrees/alpha-eng-42"
        expected.mkdir(parents=True)
        (expected / "keep.txt").write_text("private work")
        self.call("inspect-recovery", ok=False, status=1)
        self.call(ok=False)
        self.assertEqual((expected / "keep.txt").read_text(), "private work")
        expected.rename(repo / ".ai/worktrees/parked")
        expected.symlink_to(self.root, target_is_directory=True)
        self.call(ok=False)
        self.assertTrue(expected.is_symlink())
        expected.unlink()
        git(repo, "branch", "codex/alpha/eng-42", "HEAD")
        self.call("inspect-recovery", ok=False, status=1)
        self.call(ok=False)
        self.assertFalse(expected.exists())
        self.assertFalse((repo / ".ai/work").exists())

    def test_removed_ignore_and_replaced_link_are_rejected_on_read_and_resume(self):
        receipt = self.call()
        repo = Path(self.project["repository"])
        ign = repo / ".gitignore"
        saved = ign.read_text()
        ign.write_text("/.ai/work/\n")
        self.call("inspect", ok=False)
        self.call(ok=False)
        ign.write_text(saved)
        path = Path(receipt["workspace"])
        parked = path.with_name("moved-by-owner")
        path.rename(parked)
        path.symlink_to(parked, target_is_directory=True)
        self.call("inspect", ok=False)
        self.call(ok=False)
        self.assertTrue(path.is_symlink())
        self.assertTrue((parked / "product.txt").is_file())

    def test_interruption_after_registry_or_git_allocation_resumes_only_owned_work(self):
        for stage, key in (("registry", "ENG-43"), ("git", "DEMO-43")):
            with self.subTest(stage=stage):
                issue = {**self.issue, "id": str(uuid.uuid4()), "identifier": key}
                original = host.persist

                def interrupt(db, record, *, create=False):
                    if (stage == "registry" and "workflow_id" in record or stage == "git" and record["ready"]):
                        raise InterruptedError("simulated host termination")
                    return original(db, record, create=create)

                with patch.dict(os.environ, self.env), patch.object(host, "persist", interrupt):
                    # run() is the host entrypoint after main() has set its private umask.
                    old = os.umask(0o077)
                    try:
                        with self.assertRaises(InterruptedError):
                            host.run("prepare", self.project, issue)
                    finally:
                        os.umask(old)
                self.call("inspect-recovery", issue={**issue, "id": str(uuid.uuid4())}, ok=False, status=1)
                self.call("inspect-recovery", issue=issue, ok=False, status=3)
                receipt = self.call(issue=issue)
                self.assertEqual(receipt, self.call("inspect", issue=issue))
                self.assertEqual(receipt, self.call("inspect-recovery", issue=issue))
                self.assertEqual(len(list(Path(receipt["artifact_folder"]).parent.glob("*--*" + key.lower() + "*"))), 1)

    def test_new_work_uses_fetched_tip_and_resume_keeps_its_pinned_base(self):
        repo = Path(self.project["repository"])
        contributor = self.root / "contributor"
        git(self.root, "clone", self.project["origin"], contributor)

        def push_edit(value):
            (contributor / "upstream.txt").write_text(value)
            git(contributor, "add", "upstream.txt")
            git(contributor, "-c", "user.name=Symphony QA", "-c", "user.email=qa@example.invalid", "commit", "-m", value)
            git(contributor, "push", "origin", "main")
            return git(contributor, "rev-parse", "HEAD")

        first = push_edit("first change")
        receipt = self.call()
        worktree = Path(receipt["workspace"])
        self.assertEqual(git(worktree, "rev-parse", "HEAD"), first)
        self.assertNotEqual(git(repo, "rev-parse", "HEAD"), first)
        next_tip = push_edit("next change")
        self.assertEqual(self.call(), receipt)
        self.assertEqual(git(worktree, "rev-parse", "HEAD"), first)
        next_issue = self.call(issue={**self.issue, "id": str(uuid.uuid4()), "identifier": "ENG-43"})
        self.assertEqual(git(Path(next_issue["workspace"]), "rev-parse", "HEAD"), next_tip)

    def test_guidance_is_checked_on_the_fetched_base_before_creating_a_worktree(self):
        repo = Path(self.project["repository"])
        contributor = self.root / "documentation-update"
        git(self.root, "clone", self.project["origin"], contributor)
        git(contributor, "rm", "product.txt")
        git(contributor, "-c", "user.name=Symphony QA", "-c", "user.email=qa@example.invalid",
            "commit", "-m", "Remove obsolete product guide")
        git(contributor, "push", "origin", "main")

        profile = {**self.project, "guidance": ["product.txt"]}
        result = self.call(project=profile, ok=False)
        self.assertIn("guidance", result)
        self.assertEqual(git(repo, "worktree", "list", "--porcelain").count("worktree "), 1)
        self.assertFalse(any((repo / ".ai/work").glob("*/workflow.json")))

    def test_native_registry_without_matching_host_authority_is_never_adopted(self):
        project = self.project
        with patch.dict(os.environ, self.env):
            api = host.helper_api()
            manager = api.manager(project["repository"], repository_key=project["repository_key"])
            foreign = manager.initialize_provider(
                observed_work=api.observed_work("linear", "SAAS-90010", str(uuid.uuid4())),
                workflow="autonomous", goal="Pre-existing run", completion_boundary="working-tree",
                display_title="previous-run",
            )
        self.call("inspect-recovery", issue={**self.issue, "identifier": "SAAS-90010"}, ok=False, status=1)
        result = self.call(issue={**self.issue, "identifier": "SAAS-90010"}, ok=False)
        self.assertIn("Another workflow already owns", result)
        self.assertFalse((Path(project["repository"]) / ".ai/worktrees/alpha-saas-90010").exists())
        self.assertTrue((Path(foreign["artifactFolder"]) / "workflow.json").is_file())

    def test_unbound_local_reservation_is_retained_for_recovery(self):
        with patch.dict(os.environ, self.env):
            api = host.helper_api()
            manager = api.manager(self.project["repository"], repository_key=self.project["repository_key"])
            previous = manager.initialize_local(
                workflow="semi-autonomous", goal="Earlier reservation for a different host binding",
                completion_boundary="working-tree", display_title="eng-42-" + "a" * 24,
            )
        self.call("inspect-recovery", ok=False, status=1)
        self.assertIn("Another workflow already owns", self.call(ok=False))
        self.assertTrue((Path(previous["artifactFolder"]) / "workflow.json").is_file())

    def test_foreign_git_worktree_lock_cannot_be_adopted(self):
        receipt = self.call()
        workspace = Path(receipt["workspace"])
        git(workspace, "worktree", "unlock", str(workspace))
        git(workspace, "worktree", "lock", "--reason", "different owner", str(workspace))
        self.call(ok=False)
        self.call("inspect", ok=False)
        self.assertTrue((workspace / "product.txt").is_file())


if __name__ == "__main__":
    unittest.main()
