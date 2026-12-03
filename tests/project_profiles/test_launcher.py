"""Exercise project binding and session exclusion without starting a live tracker."""

import hashlib
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

CONTROL = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(CONTROL / "scripts"))
import symphony_project as launcher


class ProjectLauncherTest(unittest.TestCase):
    def test_native_start_requires_foreign_project_ownership_to_be_released(self):
        route = self.root / "routes.json"
        project = {"id": "bakery"}
        launcher.ensure_native_intake_owner(project, route)
        route.write_text(json.dumps({"owners": {"bakery": "external"}}))
        route.chmod(0o600)
        with self.assertRaisesRegex(ValueError, "The external controller owns intake"):
            launcher.ensure_native_intake_owner(project, route)
        route.write_text(json.dumps({"owners": {"bakery": "symphony", "other": "external"}}))
        launcher.ensure_native_intake_owner(project, route)
        route.write_text("{}")
        with self.assertRaisesRegex(ValueError, "verify registered"):
            launcher.ensure_native_intake_owner(project, route)

    def test_native_coordinator_owns_its_prompt_and_production_interval(self):
        self.use_portable_workflow()
        self.data["poll_interval_seconds"] = 47
        project, prompt, _ = self.load()
        self.assertTrue(project["coordinator_enabled"])
        self.assertIn("# Workflow Coordinator", prompt)
        self.assertIn("Senior Full-Stack Engineer", prompt)
        self.assertEqual(launcher.runtime_settings(project, {})["polling"]["interval_ms"], 47000)
        for value in (0, 3601, "30", 1.5, True):
            self.data["poll_interval_seconds"] = value
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "poll_interval_seconds"):
                self.load()
    def test_native_merge_requires_host_qa_and_independent_roles_in_order(self):
        workflow = self.use_portable_workflow()
        self.data.update(delivery_policy={"completion": "merge", "promote_backlog": True},
                         automatic_verification={"stage": "qa", "steps": [{"label": "Tests", "kind": "check", "argv": ["make", "test"]}]})
        for script in ("symphony_publish.py", "symphony_reviews.py", "symphony_github.py"):
            (self.source / "scripts" / script).touch()
        project, prompt, _ = self.load()
        self.assertTrue(project["coordinator_enabled"])
        self.assertIn("SYMPHONY_APPROVED", prompt)
        self.assertIn("the scheduler ranks eligible Backlog", prompt)
        workflow.write_text(workflow.read_text().replace('"id": "review"', '"id": "inspection"'))
        with self.assertRaisesRegex(ValueError, "Native merge requires"):
            self.load()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.source = self.root / "symphony"
        (self.source / "workflows").mkdir(parents=True)
        (self.source / "workflows/WORKFLOW.md").write_text("# Sample workflow\n")
        (self.source / "scripts").mkdir()
        (self.source / "scripts/symphony_workspace.py").touch()
        self.repo = self.root / "product"
        self.origin = self.root / "remote.git"
        self.git("init", "-q", "--bare", "-b", "main", str(self.origin))
        self.git("init", "-q", "-b", "main", str(self.repo))
        (self.repo / ".gitignore").write_text("/.ai/work/\n/.ai/worktrees/\n")
        (self.repo / "AGENTS.md").write_text("# Sample product\n")
        self.write_settings()
        self.git("-C", str(self.repo), "add", ".")
        self.git("-C", str(self.repo), "-c", "user.name=Example", "-c", "user.email=a@example.invalid",
                 "commit", "-qm", "Product fixture")
        self.git("-C", str(self.repo), "remote", "add", "origin", str(self.origin))
        self.git("-C", str(self.repo), "push", "-qu", "origin", "main")
        self.data = {
            "id": "sample", "name": "Sample project", "repository_key": "sample",
            "repository": str(self.repo), "origin": str(self.origin), "base_branch": "main",
            "linear_project": "sample-board", "port": 49878, "guidance": ["AGENTS.md"],
        }
        self.profile = self.root / "sample.json"
        self.env = {"SYMPHONY_STATE_HOME": str(self.root / "state")}
        self.git_env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
        self.patch_env = patch.dict(os.environ, self.git_env)
        self.patch_env.start()
        self.addCleanup(self.patch_env.stop)

    def write_settings(self, enabled=False, board="sample-board"):
        path = self.repo / ".ai/workflow.json"
        path.parent.mkdir(exist_ok=True)
        path.write_text(json.dumps({"schemaVersion": 1, "repositoryKey": "sample", "linear": {"projectSlug": board},
                                    "symphony": {"promoteBacklog": enabled}}))
        return path

    @staticmethod
    def git(*args):
        subprocess.run(["git", *args], check=True, stdin=subprocess.DEVNULL, capture_output=True,
                       env={**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull})

    def load(self, override=None):
        self.profile.write_text(json.dumps(self.data))
        return launcher.load_profile(self.profile, override, self.env, self.source)

    def use_portable_workflow(self):
        filename = "software-factory-v1.md"
        self.data["workflow"] = filename
        workflow = self.source / "workflows" / filename
        workflow.write_bytes((CONTROL / "workflows" / filename).read_bytes())
        for name in ("symphony_verify.py", "symphony_verify_source.py"):
            (self.source / "scripts" / name).touch()
        return workflow

    def test_check_reads_the_selected_source_and_fetched_product_docs_without_writes(self):
        (self.source / "workflows/release.md").write_text("Release process")
        self.data.update(workflow="release.md", repository="/moved/path")
        p, prompt, common_dir = self.load(str(self.repo))
        self.assertEqual((prompt, common_dir), ("Release process", str(self.repo / ".git")))
        self.assertEqual(p["workflow"], str(self.source / "workflows/release.md"))
        self.assertEqual(p["state_root"], str(self.root / "state/projects/sample"))
        self.assertEqual(p["verification"], [])
        self.assertFalse(Path(self.env["SYMPHONY_STATE_HOME"]).exists())
        settings = launcher.runtime_settings(p, {})
        self.assertEqual(settings["tracker"]["provider"]["project_slug"], p["linear_project"])
        self.assertEqual(settings["codex"]["thread_sandbox"], "workspace-write")
        self.assertEqual(settings["agent"]["max_turns"], 1)
        self.assertNotIn("workflow_reporting", settings)
        self.assertEqual(p["intake_owner"], "symphony")
        self.assertEqual(p["delivery_policy"]["completion"], "working-tree")
        self.assertFalse(settings["agent"]["backlog_review_enabled"])
        self.assertIsNone(p["shared_instructions"])

    def test_shared_workflow_and_digest_follow_the_selected_project(self):
        workflow = self.use_portable_workflow()
        project, native_prompt, _ = self.load()
        policy = project["delivery_policy"]
        self.assertEqual((policy["completion"], policy["promote_backlog"]), ("working-tree", False))
        portable = project["shared_instructions"]
        self.assertIn(portable, native_prompt)
        self.assertIn("symphony_report", native_prompt)
        self.assertNotIn("symphony_report", portable)
        self.assertNotIn("{{", portable)
        self.assertNotIn("{%", portable)
        self.assertIn("Readiness audit — Staff Engineer", portable)
        self.assertNotIn("Product Designer", portable)
        self.assertNotIn("Code Reviewer", portable)
        self.assertRegex(project["workflow_digest"], r"\A[0-9a-f]{64}\Z")
        self.assertEqual(self.load()[0]["workflow_digest"], project["workflow_digest"])

        self.data.update(
            intake_owner="external",
            delivery_policy={"completion": "merge"},
            automatic_verification={"stage": "qa", "steps": [
                {"label": "Run tests", "kind": "check", "argv": ["npm", "test"]}
            ]},
        )
        external, native_prompt, _ = self.load()
        self.assertEqual((external["intake_owner"], external["delivery_policy"]["completion"]), ("external", "merge"))
        self.assertIn("confirms the remote merge", external["shared_instructions"])
        self.assertNotIn("ends with verified local changes", native_prompt)
        self.assertNotEqual(external["workflow_digest"], project["workflow_digest"])
        settings = launcher.runtime_settings(external, self.env)
        self.assertFalse(settings["agent"]["backlog_review_enabled"])
        self.assertEqual(settings["project"]["workflow_digest"], external["workflow_digest"])
        self.assertNotIn("shared_instructions", settings["project"])

        with patch.dict(self.data, linear_project="different-board"):
            self.write_settings(board="different-board")
            self.assertNotEqual(self.load()[0]["workflow_digest"], external["workflow_digest"])
        self.write_settings()
        workflow.write_text(workflow.read_text() + "\nRecord the service health check.\n")
        changed, native_prompt, _ = self.load()
        self.assertIn("Record the service health check.", changed["shared_instructions"])
        self.assertIn(changed["shared_instructions"], native_prompt)
        self.assertNotEqual(changed["workflow_digest"], external["workflow_digest"])

    def test_unregistered_authority_is_rejected_for_both_runtime_owners(self):
        with patch.dict(self.data, intake_owner="external"), self.assertRaisesRegex(ValueError, "versioned shared workflow"):
            self.load()
        workflow = self.use_portable_workflow()
        for field, value, reason in (
            ("intake_owner", "other", "intake_owner"),
            ("delivery_policy", {"completion": "merge"}, "automatic_verification"),
            ("delivery_policy", {"states": {"todo": "Ready"}}, "states requires"),
            ("delivery_policy", {"states": {**launcher.STANDARD_STATES, "done": "todo"}}, "must be distinct"),
            ("delivery_policy", {"states": {**launcher.STANDARD_STATES, "todo": "Ready"}}, "standard Linear state names"),
        ):
            with self.subTest(reason=reason), patch.dict(self.data, {field: value}), self.assertRaisesRegex(ValueError, reason):
                self.load()
        with patch.dict(self.data, intake_owner="external", delivery_policy={"completion": "merge"}), \
                self.assertRaisesRegex(ValueError, "automatic_verification"):
            self.load()
        text = workflow.read_text()
        for old, new, reason in (
            ('"version": 1', '"version": true', "unsupported delivery_policy version"),
            ('"completion": "working-tree"', '"completion": "merge"', "explicit project opt-in"),
            ('"label": "Planning"', '"label": "{{ issue.title }}"', "portable Markdown"),
        ):
            with self.subTest(reason=reason, new=new), patch.dict(self.data, intake_owner="external"), \
                    self.assertRaisesRegex(ValueError, reason):
                workflow.write_text(text.replace(old, new, 1))
                self.load()

    def test_profile_states_and_backlog_nomination_follow_the_owner(self):
        self.use_portable_workflow()
        self.write_settings(True)
        native, _, _ = self.load()
        self.assertTrue(launcher.runtime_settings(native, {})["agent"]["backlog_review_enabled"])

        states = {"todo": "Ready", "backlog": "Ideas", "active": "Building", "review": "Closed", "done": "Shipped"}
        self.data.update(intake_owner="external", delivery_policy={"promote_backlog": True, "states": states})
        project, _, _ = self.load()
        settings = launcher.runtime_settings(project, {})
        self.assertEqual(settings["tracker"]["active_states"], ["Ready", "Building", "Closed"])
        self.assertIn("Shipped", settings["tracker"]["terminal_states"])
        self.assertNotIn("Closed", settings["tracker"]["terminal_states"])
        self.assertFalse(settings["agent"]["backlog_review_enabled"])
        self.assertIn("from Ideas", project["shared_instructions"])
        self.assertIn("moving it to Ready", project["shared_instructions"])

    def test_product_intake_toggle_preserves_active_delivery_for_either_owner(self):
        self.use_portable_workflow()
        self.data["intake_settings"] = ".ai/loop.json"
        board = self.data.pop("linear_project")
        path = self.repo / launcher.WORKFLOW_SETTINGS
        settings = {"schemaVersion": 1, "enabled": False, "repositoryKey": self.data["repository_key"],
                    "linear": {"project": "Sample board", "projectSlug": board}, "git": {"defaultBranch": "main"}}
        self.data["delivery_policy"] = {"promote_backlog": True}
        for owner in ("symphony", "external"):
            self.data["intake_owner"] = owner
            loaded = []
            for enabled in (True, False):
                path.write_text(json.dumps({**settings, "symphony": {"promoteBacklog": enabled}}))
                project, prompt, _ = self.load()
                self.assertEqual(project["linear_project"], board)
                self.assertIs(project["delivery_policy"]["promote_backlog"], enabled)
                self.assertEqual(launcher.runtime_settings(project, {})["agent"]["backlog_review_enabled"], enabled and owner == "symphony")
                self.assertIn(".ai/workflow.json", prompt)
                loaded.append((project["workflow_digest"], prompt))
            self.assertEqual(*loaded)
        self.data["linear_project"] = "another-board"
        with self.assertRaisesRegex(ValueError, "differs from the registered board"):
            self.load()
        del self.data["linear_project"]
        project, _, common_dir = self.load()
        self.assertFalse(Path(project["state_root"]).exists())
        launcher.bind_state(project, common_dir, launcher.DEFAULT_ENDPOINT)
        settings["linear"]["projectSlug"] = "another-board"
        path.write_text(json.dumps({**settings, "symphony": {"promoteBacklog": True}}))
        with self.assertRaisesRegex(ValueError, "differs from the registered board"):
            self.load()

    def test_product_intake_rejects_an_invalid_file_instead_of_using_a_profile_default(self):
        self.use_portable_workflow()
        self.data.update(intake_settings=".ai/loop.json", delivery_policy={"promote_backlog": True})
        path = self.repo / launcher.WORKFLOW_SETTINGS
        (self.repo / ".ai/loop.json").write_text(path.read_text())

        settings = {"schemaVersion": 1, "repositoryKey": "sample", "linear": {"projectSlug": self.data["linear_project"]},
                    "symphony": {"promoteBacklog": False}}
        for invalid in ({"schemaVersion": True}, {"repositoryKey": "another-repo"}, {"linear": {"project": "Name"}},
                        {"linear": {"projectSlug": "00000000-0000-0000-0000-000000000000"}}, {"symphony": {}},
                        {"symphony": {"promoteBacklog": "true"}}, {"symphony": {"promoteBacklog": True, "unknown": 7}}):
            path.write_text(json.dumps({**settings, **invalid}))
            with self.subTest(invalid=invalid), self.assertRaisesRegex(ValueError, r"\.ai/workflow\.json"):
                self.load()
        for content in ("{", '{"repositoryKey":"a","repositoryKey":"b"}', " " * 65_537):
            path.write_text(content)
            with self.assertRaisesRegex(ValueError, r"\.ai/workflow\.json"):
                self.load()
        path.unlink()
        with self.assertRaisesRegex(ValueError, r"\.ai/workflow\.json"):
            self.load()
        other = self.root / "foreign.json"
        other.write_text(json.dumps(settings))
        path.symlink_to(other)
        with self.assertRaisesRegex(ValueError, "without symlinks"):
            self.load()
        for invalid in ("../foreign.json", "foreign.json", ".ai/work/foreign.json"):
            with patch.dict(self.data, intake_settings=invalid), self.assertRaisesRegex(ValueError, "intake_settings"):
                self.load()

    def test_settings_only_require_the_workflow_file_to_be_git_visible(self):
        with (self.repo / ".gitignore").open("a") as stream:
            stream.write("/.ai/loop.json\n")
        project, _, _ = self.load()
        p = self.repo / launcher.WORKFLOW_SETTINGS
        p.chmod(0o600)
        current = json.loads(p.read_bytes())
        current["note"] = "上" * 10_000
        p.write_text(json.dumps(current, ensure_ascii=False))
        launcher.save_workflow_settings(project, hashlib.sha256(p.read_bytes()).hexdigest(), "sample-board", True)
        self.assertLessEqual(p.stat().st_size, launcher.MAX_SETTINGS_BYTES)
        self.assertEqual(p.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(p.read_bytes())["note"], current["note"])
        self.assertTrue(self.load()[0]["delivery_policy"]["promote_backlog"])
        for invalid in ("NaN", "Infinity", "-Infinity", '"\\uD800"', '{"\\uD800": true}'):
            p.write_text(json.dumps(current, ensure_ascii=False)[:-1] + ', "other": ' + invalid + '}')
            with self.assertRaises(launcher.ProjectSettingsError):
                self.load()

    def test_recovery_requires_the_original_workflow_and_board(self):
        self.use_portable_workflow()
        self.data.update(intake_owner="external")
        project, _, _ = self.load()
        slot = {"projectId": "sample", "workflowDigest": project["workflow_digest"], "workflowBoard": project["linear_project"],
                "phase": "checkpoint", "profile": str(self.profile), "symphony": str(self.source), "issueUuid": "issue", "runId": "run"}
        # The persisted fingerprint uses the original version-1 label across a filename migration.
        authority = {k: project.get(k) for k in ("id", "repository_key", "origin", "base_branch", "linear_project",
                     "guidance", "verification", "automatic_verification", "intake_owner", "delivery_policy")}
        authority["delivery_policy"] = {**project["delivery_policy"], "promote_backlog": ".ai/loop.json#symphony.promoteBacklog"}
        old_prompt = project["shared_instructions"].replace(".ai/workflow.json", ".ai/loop.json")
        original = json.dumps([Path(project["workflow"]).read_text(), old_prompt, authority], sort_keys=True, separators=(",", ":"))
        self.assertEqual(hashlib.sha256(original.encode()).hexdigest(), slot["workflowDigest"])
        self.data["intake_settings"] = ".ai/private-intake.json"
        project, _, _ = self.load()
        legacy_file_policy = {**authority["delivery_policy"], "promote_backlog": ".ai/private-intake.json#symphony.promoteBacklog"}
        custom_prompt = old_prompt.replace(".ai/loop.json", ".ai/private-intake.json")
        custom = json.dumps([Path(project["workflow"]).read_text(), custom_prompt, {**authority, "delivery_policy": legacy_file_policy}],
                            sort_keys=True, separators=(",", ":"))
        custom_digest = hashlib.sha256(custom.encode()).hexdigest()
        self.assertIn(custom_digest, project["compatible_workflow_digests"])
        (self.repo / launcher.WORKFLOW_SETTINGS).unlink()
        with patch.object(launcher, "default_state_home", return_value=Path(self.env["SYMPHONY_STATE_HOME"])):
            for digest in (slot["workflowDigest"], *project["compatible_workflow_digests"]):
                recovered = launcher.load_assigned_profile(self.profile, self.source, {**slot, "workflowDigest": digest})[0]
                self.assertTrue(recovered["setup_required"])
                self.assertFalse(recovered["delivery_policy"]["promote_backlog"])
                self.assertEqual(recovered["workflow_digest"], digest)
            for changes in ({"workflowBoard": "other-board"}, {"workflowDigest": "wrong"}, {"projectId": "other"},
                            {"phase": "done"}, {"symphony": "/other"}):
                with self.subTest(changes=changes), self.assertRaises(ValueError):
                    launcher.load_assigned_profile(self.profile, self.source, {**slot, **changes})
        with self.assertRaises(launcher.ProjectSettingsError):
            self.load()

    def test_dashboard_save_preserves_other_fields_and_rejects_stale_edits_and_wrong_board(self):
        project, _, common = self.load()
        launcher.bind_state(project, common, launcher.DEFAULT_ENDPOINT)
        project["linear_project"] = None  # A fresh form still checks the existing private identity.
        path = self.repo / launcher.WORKFLOW_SETTINGS
        loop = self.repo / ".ai/loop.json"
        loop.write_text('{"enabled": true}')
        data = json.loads(path.read_bytes())
        data.update(operatorNote="keep this")
        data["linear"]["description"] = "Sample board"
        path.write_text(json.dumps(data))
        revision = hashlib.sha256(path.read_bytes()).hexdigest()
        launcher.save_workflow_settings(project, revision, "sample-board", True)
        updated = json.loads(path.read_bytes())
        self.assertEqual(updated, {**data, "symphony": {"promoteBacklog": True}})
        with self.assertRaisesRegex(ValueError, "changed"):
            launcher.save_workflow_settings(project, revision, "sample-board", False)
        with self.assertRaisesRegex(ValueError, "another project"):
            launcher.save_workflow_settings(project, hashlib.sha256(path.read_bytes()).hexdigest(), "different-board", False)
        path.unlink()
        launcher.save_workflow_settings(project, "missing", "sample-board", False)
        with self.assertRaisesRegex(ValueError, "changed"):
            launcher.save_workflow_settings(project, "missing", "sample-board", True)
        path.write_text("broken")
        launcher.save_workflow_settings(project, hashlib.sha256(b"broken").hexdigest(), "sample-board", False)
        self.assertFalse(json.loads(path.read_bytes())["symphony"]["promoteBacklog"])
        path.unlink()
        path.symlink_to(loop)
        with self.assertRaises(OSError):
            launcher.save_workflow_settings(project, "missing", "sample-board", True)
        self.assertEqual(loop.read_text(), '{"enabled": true}')

    def test_launcher_binds_control_to_the_profile_and_the_fixture_state_home(self):
        self.use_portable_workflow()
        self.data["intake_owner"] = "external"
        project, prompt, common = self.load()
        home = self.root / "host-home"
        socket_path = self.root / "state" / "external.sock"
        env = {**self.env, "LINEAR_API_KEY": "test-only",
               "SYMPHONY_INTAKE_OWNER": "other", "SYMPHONY_PROJECT_ID": "other",
               "SYMPHONY_CONTROL_SOCKET": str(self.root / "unrelated.sock")}
        with (patch.dict(os.environ, HOME=str(home)), patch.object(launcher, "runtime_command", return_value=["symphony"]),
              patch.object(launcher, "check_port"), patch.object(launcher, "run_child", return_value=0) as run):
            launcher.start(project, prompt, common, launcher.runtime_settings(project, env), env, self.source)
            child = run.call_args.args[2]
            self.assertEqual(child["SYMPHONY_INTAKE_OWNER"], "external")
            self.assertEqual(child["SYMPHONY_PROJECT_ID"], "sample")
            self.assertEqual(child["SYMPHONY_CONTROL_SOCKET"], str(home / ".local/state/software-factory/external-controller/control.sock"))
            operator = Path(project["state_root"]) / ".symphony/operator-state.json"
            self.assertEqual(json.loads(operator.read_text()), {"paused": True, "holds": {}, "instructions": {}})
            self.assertEqual(operator.stat().st_mode & 0o777, 0o600)
            saved_state = '{"paused":true,"holds":{"existing":"owner decision"},"instructions":{}}'
            operator.write_text(saved_state)
            env["SYMPHONY_TEST_CONTROL_SOCKET"] = str(socket_path)
            with self.assertRaisesRegex(ValueError, "fixture endpoint"):
                launcher.start(project, prompt, common, launcher.runtime_settings(project, env), env, self.source)
            env["SYMPHONY_TEST_LINEAR_ENDPOINT"] = "http://127.0.0.1:48033/graphql"
            fixture = launcher.runtime_settings(project, env)
            with patch.object(launcher, "bind_state"):
                launcher.start(project, prompt, common, fixture, env, self.source)
                self.assertEqual(run.call_args.args[2]["SYMPHONY_CONTROL_SOCKET"], str(socket_path))
                self.assertEqual(operator.read_text(), saved_state)
                with patch.dict(env, SYMPHONY_TEST_CONTROL_SOCKET=str(self.root / "outside.sock")), \
                        self.assertRaisesRegex(ValueError, "isolated state home"):
                    launcher.start(project, prompt, common, fixture, env, self.source)
            del env["SYMPHONY_TEST_CONTROL_SOCKET"], env["SYMPHONY_TEST_LINEAR_ENDPOINT"]
            self.data["intake_owner"] = "symphony"
            native, prompt, common = self.load()
            launcher.start(native, prompt, common, launcher.runtime_settings(native, env), env, self.source)
            self.assertEqual(run.call_args.args[2]["SYMPHONY_INTAKE_OWNER"], "symphony")
            self.assertNotIn("SYMPHONY_CONTROL_SOCKET", run.call_args.args[2])

    def test_shared_reporting_is_validated_and_copied_only_to_runtime_header(self):
        workflow = self.source / "workflows/WORKFLOW.md"
        workflow.write_text((CONTROL / "workflows/WORKFLOW.md").read_text())
        project, prompt, _ = self.load()
        settings = launcher.runtime_settings(project, self.env)
        self.assertTrue(prompt.startswith("# Deliver the selected issue"))
        self.assertEqual(settings["workflow_reporting"]["version"], 1)
        self.assertEqual(settings["workflow_reporting"]["stages"][0]["id"], "plan")
        self.assertNotIn("workflow_reporting", settings["project"])
        reporting = settings["workflow_reporting"]
        reporting["stages"][0]["team"] = ["not-declared"]
        workflow.write_text("---\n" + json.dumps({"workflow_reporting": reporting}) + "\n---\n" + prompt)
        with self.assertRaisesRegex(ValueError, "declared roles"):
            self.load()

    def test_automatic_host_verification_is_opt_in_and_preserves_exact_commands(self):
        self.assertNotIn("automatic_verification", self.load()[0])

        workflow = self.source / "workflows/WORKFLOW.md"
        workflow.write_text((CONTROL / "workflows/WORKFLOW.md").read_text())
        (self.source / "scripts/symphony_verify.py").touch()
        (self.source / "scripts/symphony_verify_source.py").touch()
        self.data.update(
            verification=["npm", "run", "test:browser"],
            automatic_verification={
                "stage": "qa",
                "steps": [
                    {"label": "Install dependencies", "kind": "prepare", "argv": ["npm", "ci"]},
                    {"label": "Run verification", "kind": "check", "argv": ["npm", "run", "verify"]},
                ],
            },
        )
        project, _, _ = self.load()
        settings = launcher.runtime_settings(project, self.env)["project"]
        policy = settings["automatic_verification"]
        self.assertEqual(settings["verification"], ["npm", "run", "test:browser"])
        self.assertEqual(policy["stage"], "qa")
        self.assertEqual([step["kind"] for step in policy["steps"]], ["prepare", "check"])
        self.assertEqual([step["argv"] for step in policy["steps"]], [
            ["npm", "ci"], ["npm", "run", "verify"],
        ])

    def test_automatic_verification_requires_a_known_stage_and_fixed_bounded_argv(self):
        workflow = self.source / "workflows/WORKFLOW.md"
        workflow.write_text((CONTROL / "workflows/WORKFLOW.md").read_text())
        helper = self.source / "scripts/symphony_verify.py"
        helper.touch()
        (self.source / "scripts/symphony_verify_source.py").touch()
        step = {"label": "Verify the workspace", "kind": "check", "argv": ["npm", "run", "verify"]}
        invalid = (
            None, {}, {"stage": "unknown", "steps": [step]},
            {"stage": "qa", "steps": [step], "command": "npm"},
            {"stage": "qa", "steps": [step] * 9},
            *({"stage": "qa", "steps": [{**step, **change}]} for change in (
                {"kind": "prepare"}, {"kind": "unknown"}, {"shell": True},
                {"label": "x" * 81}, {"label": "two\nlines"}, {"argv": "npm run verify"},
                {"argv": []}, {"argv": ["npm"] * 17}, {"argv": ["x" * 257]},
            )),
        )
        for policy in invalid:
            with self.subTest(policy=policy), patch.dict(self.data, automatic_verification=policy), self.assertRaises(ValueError):
                self.load()

        with patch.dict(self.data, automatic_verification={"stage": "qa", "steps": [step]}):
            helper.unlink()
            with self.assertRaisesRegex(ValueError, "verification helper is missing"):
                self.load()
            helper.touch()
            workflow.write_text("Workflow without reporting")
            with self.assertRaisesRegex(ValueError, "stage must be declared"):
                self.load()

    def test_offline_reporting_replay_matches_shared_workflow(self):
        subprocess.run([sys.executable, "-B", "scripts/generate_dashboard_workflow.py", "--check"],
                       cwd=CONTROL, check=True, capture_output=True)

    def test_rejects_wrong_repo_ref_and_unsafe_paths(self):
        for change in (
            {"origin": str(self.root / "other.git")}, {"base_branch": "other"},
            {"repository": str(self.repo / ".git")}, {"guidance": ["../secret"]},
            {"guidance": ["README-only-on-a-different-branch.md"]}, {"workflow": "../README.md"},
            {"id": "../../../sample"}, {"port": True},
        ):
            with self.subTest(change=change), patch.dict(self.data, change), self.assertRaises(ValueError):
                self.load()
        linked = self.root / "linked"
        self.git("-C", str(self.repo), "worktree", "add", "-q", "-b", "other", str(linked), "HEAD")
        with self.assertRaisesRegex(ValueError, "main Git checkout"):
            self.load(str(linked))
        with patch.dict(self.env, SYMPHONY_STATE_HOME=str(self.repo / "private")), self.assertRaises(ValueError):
            self.load()

    def test_rejects_effective_ignore_or_nonprompt_workflow_changes(self):
        (self.repo / ".gitignore").write_text("/.ai/\n")
        with self.assertRaisesRegex(ValueError, "worktrees"):
            self.load()
        self.git("-C", str(self.repo), "restore", ".gitignore")
        (self.repo / launcher.WORKFLOW_SETTINGS).unlink()
        (self.repo / ".ai").rmdir()
        (self.repo / ".ai").symlink_to(self.root, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "Unsafe target"):
            self.load()
        (self.repo / ".ai").unlink()
        self.write_settings()
        (self.source / "workflows/WORKFLOW.md").write_text("---\ntracker: {}\n---\nShared")
        with self.assertRaisesRegex(ValueError, "front matter"):
            self.load()

    def test_fixture_controls_require_a_loopback_endpoint_and_private_state(self):
        p, _, _ = self.load()
        for env in ({"SYMPHONY_TEST_CODEX": "/bin/echo"},
                    {"SYMPHONY_TEST_TURN_TIMEOUT_MS": "18000"},
                    {"SYMPHONY_TEST_LINEAR_ENDPOINT": "http://127.0.0.1:10214/graphql"},
                    {**self.env, "SYMPHONY_TEST_LINEAR_ENDPOINT": "https://example.org/graphql"},
                    {**self.env, "SYMPHONY_TEST_LINEAR_ENDPOINT": "http://user:pass@127.0.0.1:1/graphql"}):
            with self.subTest(env=env), self.assertRaises(ValueError):
                launcher.runtime_settings(p, env)
        valid = {**self.env, "SYMPHONY_TEST_LINEAR_ENDPOINT": "http://127.0.0.1:49122/graphql",
                 "SYMPHONY_TEST_POLL_INTERVAL_MS": "350", "SYMPHONY_TEST_TURN_TIMEOUT_MS": "18000"}
        settings = launcher.runtime_settings(p, valid)
        self.assertEqual(settings["polling"]["interval_ms"], 350)
        self.assertEqual(settings["codex"]["turn_timeout_ms"], 18000)
        with self.assertRaises(ValueError):
            launcher.runtime_settings(p, {**valid, "SYMPHONY_TEST_TURN_TIMEOUT_MS": "0"})

    @staticmethod
    def key_file(home, profile_id, contents):
        path = home / ".config" / "software-factory" / profile_id / "linear-api-key"
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        path.write_bytes(contents)
        path.chmod(0o600)
        return path

    def test_live_start_loads_only_the_selected_profile_key_and_keeps_it_out_of_the_snapshot(self):
        profile, prompt, common = self.load()
        settings = launcher.runtime_settings(profile, self.env)
        home = self.root / "credential-home"
        self.key_file(home, "sample", b"selected-fixture-key\n")
        self.key_file(home, "another-profile", b"other-fixture-key")
        keys = []

        def inspect_child(argv, _cwd, env, _fds):
            keys.append(env["LINEAR_API_KEY"])
            snapshot = Path(argv[-1]).read_text()
            self.assertNotIn(env["LINEAR_API_KEY"], snapshot)
            self.assertNotIn("other-fixture-key", snapshot)
            self.assertIn("$LINEAR_API_KEY", snapshot)
            return 0

        with (patch.dict(os.environ, HOME=str(home)), patch.object(launcher, "runtime_command", return_value=["symphony"]),
              patch.object(launcher, "check_port"), patch.object(launcher, "run_child", side_effect=inspect_child)):
            self.assertEqual(launcher.start(profile, prompt, common, settings, self.env, self.source), 0)
            with patch.object(launcher, "read_profile_linear_key", side_effect=AssertionError("file opened despite env key")):
                env = {**self.env, "LINEAR_API_KEY": "override-fixture-key"}
                self.assertEqual(launcher.start(profile, prompt, common, settings, env, self.source), 0)

        self.assertEqual(keys, ["selected-fixture-key", "override-fixture-key"])
        self.assertNotIn("LINEAR_API_KEY", self.env)

    def test_live_key_rejects_unsafe_files_and_never_reports_their_contents(self):
        home = self.root / "credential-home"
        key = self.key_file(home, "sample", b"private-fixture-key")
        peer = self.key_file(home, "other", b"another-private-key")

        with patch.dict(os.environ, HOME=str(home)):
            key.chmod(0o640)
            with self.assertRaisesRegex(ValueError, "owner-only regular file"):
                launcher.read_profile_linear_key("sample")

            key.unlink()
            key.symlink_to(peer)
            with self.assertRaisesRegex(ValueError, "owner-only regular file"):
                launcher.read_profile_linear_key("sample")

            key.unlink()
            os.link(peer, key)
            with self.assertRaisesRegex(ValueError, "one link"):
                launcher.read_profile_linear_key("sample")

            key.unlink()
            os.mkfifo(key, 0o600)
            with self.assertRaisesRegex(ValueError, "regular file"):
                launcher.read_profile_linear_key("sample")

            key.unlink()
            with self.assertRaisesRegex(ValueError, r"LINEAR_API_KEY.*software-factory/sample/linear-api-key"):
                launcher.read_profile_linear_key("sample")

            for contents in (b"invalid-private-key\nsecond-line", b"invalid-private-key\xff", b"x" * 4097):
                with self.subTest(length=len(contents)):
                    self.key_file(home, "sample", contents)
                    with self.assertRaises(ValueError) as failure:
                        launcher.read_profile_linear_key("sample")
                    self.assertNotIn("invalid-private-key", str(failure.exception))

    def test_live_key_requires_trusted_directory_descriptors_for_the_selected_profile(self):
        home = self.root / "credential-home"
        key = self.key_file(home, "sample", b"selected-fixture-key")
        config = home / ".config"
        with patch.dict(os.environ, HOME=str(home)):
            config.chmod(0o775)
            with self.assertRaisesRegex(ValueError, "directories must be owner-owned and protect writes"):
                launcher.read_profile_linear_key("sample")
            config.chmod(0o755)

            actual = key.parent.with_name("other")
            key.parent.rename(actual)
            key.parent.symlink_to(actual, target_is_directory=True)
            with self.assertRaisesRegex(ValueError, "owner-only regular file"):
                launcher.read_profile_linear_key("sample")

            with self.assertRaisesRegex(ValueError, "Invalid profile ID"):
                launcher.read_profile_linear_key("../other")

    def test_check_and_fixture_start_do_not_read_local_credentials(self):
        profile, prompt, common = self.load()
        home = self.root / "credential-home"
        self.key_file(home, "sample", b"private-fixture-key")
        env = {**self.env, "SYMPHONY_TEST_LINEAR_ENDPOINT": "http://127.0.0.1:49122/graphql"}
        settings = launcher.runtime_settings(profile, env)

        with (patch.dict(os.environ, HOME=str(home), **self.env),
              patch.object(launcher, "read_profile_linear_key", side_effect=AssertionError("credential opened")),
              patch.object(sys, "argv", ["symphony_project.py", "check", str(self.profile)]),
              patch("builtins.print") as output):
            self.assertEqual(launcher.main(), 0)
            self.assertTrue(any("(sample)" in str(call.args) for call in output.call_args_list))
            self.assertNotIn("private-fixture-key", output.call_args.args[0])

            with (patch.object(launcher, "runtime_command", return_value=["symphony"]),
                  patch.object(launcher, "check_port"),
                  patch.object(launcher, "run_child", return_value=0) as run):
                self.assertEqual(launcher.start(profile, prompt, common, settings, env, self.source), 0)
                self.assertEqual(run.call_args.args[2]["LINEAR_API_KEY"], "symphony-local-fixture")

    def test_state_refuses_another_board_checkout_or_tracker_mode(self):
        p, _, common = self.load()
        launcher.bind_state(p, common, launcher.DEFAULT_ENDPOINT)
        launcher.bind_state(p, common, launcher.DEFAULT_ENDPOINT)
        with self.assertRaisesRegex(ValueError, "another project"):
            launcher.bind_state({**p, "linear_project": "elsewhere"}, common, launcher.DEFAULT_ENDPOINT)
        with self.assertRaisesRegex(ValueError, "another project"):
            launcher.bind_state(p, common, "http://127.0.0.1:4055/graphql")

    def test_restart_after_http_connection_closes_but_refuse_an_active_listener(self):
        with socket.socket() as listener:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            port = listener.getsockname()[1]
            with self.assertRaisesRegex(ValueError, "port is in use"):
                launcher.check_port(port)
            with socket.create_connection(("127.0.0.1", port)) as client:
                connection, _ = listener.accept()
                connection.close()  # Active close leaves TIME_WAIT on the dashboard port.
                self.assertEqual(client.recv(1), b"")
        launcher.check_port(port)

    def test_second_process_cannot_start_same_board_under_another_state_or_port(self):
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            self.data["port"] = sock.getsockname()[1]
        (self.source / "elixir/bin").mkdir(parents=True)
        script = self.source / "elixir/bin/symphony"
        args_file = self.root / "child.json"
        script.write_text("#!" + sys.executable + "\n" + """
from pathlib import Path
import hashlib, json, os, signal, sys
snapshot = Path(sys.argv[-1]); digest = hashlib.sha256(snapshot.read_bytes()).hexdigest()
record = [os.environ["LINEAR_API_KEY"], digest == os.environ["SYMPHONY_PROJECT_SNAPSHOT_SHA256"], sys.argv[-1]]
Path(os.environ["SAMPLE_RESULT"]).write_text(json.dumps(record))
signal.pause()
""")
        script.chmod(0o700)
        command = self.source / "scripts/symphony_project.py"
        command.write_bytes(Path(launcher.__file__).read_bytes())
        # The fixture substitutes only the toolchain wrapper; the CLI and its
        # generated settings, process lifetime and lock paths are real.
        mise = self.root / "mise"
        mise.write_text('#!/bin/sh\nshift 2\nexec "$@"\n')
        mise.chmod(0o700)
        private_home = self.root / "home"
        private_home.mkdir()
        self.env.update(
            HOME=str(private_home), PATH=str(self.root) + os.pathsep + os.environ["PATH"],
            SYMPHONY_TEST_LINEAR_ENDPOINT="http://127.0.0.1:49122/graphql",
            LINEAR_API_KEY="real-token-must-stay-private", SAMPLE_RESULT=str(args_file),
        )
        self.profile.write_text(json.dumps(self.data))
        argv = [sys.executable, "-B", str(command), "start", str(self.profile)]
        proc = subprocess.Popen(argv, env={**os.environ, **self.env}, stderr=subprocess.PIPE)
        try:
            end = time.monotonic() + 8
            while not args_file.exists() and proc.poll() is None and time.monotonic() < end:
                time.sleep(0.02)
            self.assertTrue(args_file.is_file())
            key, matches_hash, snapshot = json.loads(args_file.read_text())
            self.assertEqual(key, "symphony-local-fixture")
            self.assertTrue(matches_hash)
            self.assertNotIn("real-token", Path(snapshot).read_text())
            self.assertEqual(Path(snapshot).stat().st_mode & 0o777, 0o400)
            self.data.update(id="different-profile", port=49223)
            self.profile.write_text(json.dumps(self.data))
            duplicate = subprocess.run(argv, env={**os.environ, **self.env, "SYMPHONY_STATE_HOME": str(self.root / "other")},
                                       capture_output=True, text=True, timeout=5)
            self.assertNotEqual(duplicate.returncode, 0)
            self.assertIn("Another Symphony session", duplicate.stderr)
        finally:
            proc.send_signal(signal.SIGTERM)
            proc.communicate(timeout=8)
        self.assertFalse(Path(snapshot).exists())


if __name__ == "__main__":
    unittest.main()
