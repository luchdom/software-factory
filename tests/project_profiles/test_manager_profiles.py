"""Exercise read-only setup and guarded saves with disposable Git and Linear."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

SOURCE = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SOURCE / "scripts"))

import symphony_manager_profiles as manager
import symphony_project as launcher


SLUG = "abc123def456"
BOARD_URL = f"https://linear.app/fixture/project/bakery-{SLUG}/overview"
STATE_ROWS = [
    {"name": "Backlog", "type": "backlog"},
    {"name": "Todo", "type": "unstarted"},
    {"name": "In Progress", "type": "started"},
    {"name": "In Review", "type": "started"},
    {"name": "Done", "type": "completed"},
]


def connection(nodes):
    return {"nodes": nodes, "pageInfo": {"hasNextPage": False}}


class LinearFixture(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        key = self.headers.get("Authorization")
        self.server.calls.append((key, body))
        if key not in self.server.allowed_keys:
            self.respond(403, {"errors": [{"message": f"Invalid fixture key {key}"}]})
        elif body["query"] == manager.READ_CONNECTION:
            self.respond(200, {"data": {"viewer": {"id": "fixture-viewer"}}})
        elif body["query"] == manager.READ_PROJECT:
            slug = body["variables"]["projectSlug"]
            project = self.server.project if slug == SLUG and key in self.server.project_keys else None
            self.respond(200, {"data": {"project": project}})
        else:
            self.respond(400, {"errors": [{"message": "Only validation queries are allowed"}]})

    def respond(self, status, value):
        contents = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(contents)))
        self.end_headers()
        self.wfile.write(contents)

    def log_message(self, _format, *_args):
        pass


class ManagedProfilesTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.repo = self.root / "bakery"
        self.remote = self.root / "remote.git"
        self.state = self.root / "state"
        self.env = patch.dict(os.environ, {"GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull})
        self.env.start()
        self.addCleanup(self.env.stop)
        self.git("init", "-q", "--bare", "-b", "main", str(self.remote))
        self.git("init", "-q", "-b", "main", str(self.repo))
        self.ignore = self.repo / ".gitignore"
        self.ignore.write_bytes(b"# Keep the existing rule\r\n/cache/")
        self.workflow = self.repo / ".ai/workflow.json"
        (self.repo / "AGENTS.md").write_text("# Product guidance\n")
        self.git("-C", str(self.repo), "add", ".")
        self.git("-C", str(self.repo), "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-qm", "Fixture initial checkout")
        self.git("-C", str(self.repo), "remote", "add", "origin", str(self.remote))
        self.git("-C", str(self.repo), "push", "-qu", "origin", "main")
        self.index = (self.repo / ".git/index").read_bytes()
        self.linear = ThreadingHTTPServer(("127.0.0.1", 0), LinearFixture)
        self.linear.calls = []
        self.linear.allowed_keys = {"key-a", "key-b"}
        self.linear.project_keys = {"key-a"}
        self.linear.project = {
            "id": "fixture-stable-id", "slugId": SLUG, "name": "Bakery", "url": BOARD_URL,
            "archivedAt": None, "teams": connection([{"states": connection(STATE_ROWS)}]),
        }
        thread = threading.Thread(target=self.linear.serve_forever, kwargs={"poll_interval": 0.01})
        thread.start()
        self.addCleanup(self.stop_linear, thread)
        self.endpoint = f"http://127.0.0.1:{self.linear.server_port}/graphql"
        self.store = manager.ProfileStore(self.state / "manager", SOURCE, self.endpoint)
        self.account = self.store.add_connection("Bakery workspace", "key-a")

    def stop_linear(self, thread):
        self.linear.shutdown()
        self.linear.server_close()
        thread.join()

    @staticmethod
    def git(*args):
        subprocess.run(["git", *args], check=True, stdin=subprocess.DEVNULL, capture_output=True)

    def draft(self, **edits):
        inspected = self.store.inspect(str(self.repo))
        return {**inspected["draft"], "linear_project": BOARD_URL, "connection_id": self.account["id"], **edits}

    def checked(self, **edits):
        draft = self.draft(**edits)
        result = self.store.validate(draft)
        self.assertTrue(result["valid"], result["missing_states"])
        return {**draft, "linear_project": result["slug"], "validation": result["validation"]}

    def test_inspect_and_validate_are_read_only_then_save_applies_explicit_repairs(self):
        before = self.ignore.read_bytes()
        inspected = self.store.inspect(str(self.repo))
        self.assertEqual(inspected["missing_ignore"], list(manager.IGNORE_RULES))
        self.assertEqual(inspected["draft"]["base_branch"], "main")
        self.assertEqual(inspected["draft"]["origin"], str(self.remote))
        self.assertEqual(inspected["draft"]["workflow"], "software-factory-v1.md")
        self.assertFalse(inspected["workflow_exists"])
        draft = self.checked()
        self.assertEqual(self.ignore.read_bytes(), before)
        self.assertFalse(self.workflow.parent.exists())
        self.assertEqual(self.store.list_profiles(), [])
        with self.assertRaisesRegex(ValueError, "Approve the listed Git ignore rules"):
            self.store.save(draft)
        self.assertEqual(self.ignore.read_bytes(), before)
        self.assertFalse(self.workflow.exists())
        saved = self.store.save(draft, repair_ignore=True)
        self.assertEqual(saved["linear_name"], "Bakery")
        self.assertEqual(saved["linear_url"], BOARD_URL)
        self.assertEqual(saved["linear_id"], "fixture-stable-id")
        self.assertEqual(self.ignore.read_bytes(), before + b"\r\n/.ai/work/\r\n/.ai/worktrees/\r\n")
        self.assertEqual(json.loads(self.workflow.read_text()), {
            "schemaVersion": 1, "repositoryKey": "bakery", "linear": {"projectSlug": SLUG},
            "symphony": {"promoteBacklog": False},
        })
        self.assertEqual((self.repo / ".git/index").read_bytes(), self.index)
        self.assertFalse((self.state / "projects").exists())
        self.assertFalse((self.state / "manager/authority.json").exists())
        self.assertEqual(self.store.list_profiles(), [saved])
        launch = self.store.profile_path(saved["id"])
        key = self.store.key_path(self.account["id"])
        self.assertEqual([stat.S_IMODE(path.stat().st_mode) for path in (launch, key)], [0o600, 0o600])
        self.assertEqual(self.store.read_key(self.account["id"]), "key-a")
        self.assertNotIn("key-a", json.dumps(self.store.list_profiles() + self.store.list_connections()))
        self.assertNotIn("connection_id", json.loads(launch.read_text()))
        self.assertEqual({request["query"] for _, request in self.linear.calls}, {manager.READ_CONNECTION, manager.READ_PROJECT})

    def test_saved_project_repairs_invalid_workflow_through_the_same_editor(self):
        saved = self.store.save(self.checked(), repair_ignore=True)
        self.workflow.write_text("{invalid")
        inspection = self.store.inspect(str(self.repo))
        self.assertIn("valid JSON", inspection["workflow_error"])
        self.assertEqual(inspection["draft"]["linear_project"], SLUG)
        self.assertFalse(inspection["draft"]["promote_backlog"])
        self.assertEqual(self.workflow.read_text(), "{invalid")
        self.assertEqual(self.store.save(self.checked()), saved)
        self.assertEqual(json.loads(self.workflow.read_text())["linear"]["projectSlug"], SLUG)

    def test_rename_connection_preserves_saved_profile_and_key(self):
        saved = self.store.save(self.checked(), repair_ignore=True)
        identifier = self.account["id"]
        key = self.store.key_path(identifier)
        original = key.read_bytes(), key.stat().st_ino
        calls = list(self.linear.calls)

        self.store.rename_connection(identifier, "Workspace Linear", self.account["name"])

        self.assertEqual(self.store.list_connections(), [{"id": identifier, "name": "Workspace Linear"}])
        self.assertEqual(self.store.get_profile(saved["id"]), saved)
        self.assertEqual((key.read_bytes(), key.stat().st_ino), original)
        self.assertEqual(self.linear.calls, calls)
        with self.assertRaisesRegex(ValueError, "name changed"):
            self.store.rename_connection(identifier, "Stale edit", self.account["name"])
        with self.assertRaisesRegex(ValueError, "at most 96"):
            self.store.rename_connection(identifier, "a" * 97, "Workspace Linear")
        self.assertEqual(self.store.list_connections(), [{"id": identifier, "name": "Workspace Linear"}])

    def test_existing_file_is_preserved_and_edit_leaves_previous_launch_input_pinned(self):
        self.ignore.write_text("/.ai/work/\n/.ai/worktrees/\n")
        self.workflow.parent.mkdir()
        existing = {
            "schemaVersion": 1, "repositoryKey": "stable-bakery-key",
            "linear": {"projectSlug": SLUG, "anotherField": "preserve"},
            "symphony": {"promoteBacklog": True}, "productMetadata": {"keep": "untouched"},
        }
        contents = json.dumps(existing, sort_keys=False).encode()
        self.workflow.write_bytes(contents)
        unrelated = self.workflow.parent / "loop.json"
        unrelated.write_bytes(b'{"keep":true}\n')
        draft = self.checked()
        self.assertEqual(draft["repository_key"], "stable-bakery-key")
        self.assertTrue(draft["promote_backlog"])
        saved = self.store.save(draft)
        self.assertEqual(self.workflow.read_bytes(), contents)
        self.assertNotIn("promote_backlog", json.loads((self.state / "manager/profiles/stable-bakery-key.json").read_text()))
        previous = self.store.profile_path(saved["id"])
        previous_bytes = previous.read_bytes()
        changed = self.store.save(self.checked(name="Updated bakery", promote_backlog=False, intake_owner="external"))
        current = self.store.profile_path(changed["id"])
        self.assertNotEqual(previous, current)
        self.assertEqual(previous.read_bytes(), previous_bytes)
        self.assertEqual(json.loads(current.read_text())["intake_owner"], "external")
        self.assertEqual(json.loads(self.workflow.read_text()), {**existing, "symphony": {"promoteBacklog": False}})
        self.workflow.write_bytes(contents)
        self.assertTrue(self.store.get_profile(saved["id"])["promote_backlog"])
        self.assertEqual(unrelated.read_bytes(), b'{"keep":true}\n')
        self.assertEqual((self.repo / ".git/index").read_bytes(), self.index)

    def test_changed_repository_inputs_and_connection_invalidate_a_checked_draft(self):
        before = self.ignore.read_bytes()
        draft = self.checked()
        self.linear.project_keys.add("key-b")
        other = self.store.add_connection("A second workspace connection", "key-b")
        for changed in ({**draft, "connection_id": other["id"]}, {**draft, "promote_backlog": True},
                        {**draft, "guidance": ["AGENTS.md"]}):
            with self.subTest(changed=changed), self.assertRaisesRegex(ValueError, "exact project draft"):
                self.store.save(changed, repair_ignore=True)
        self.assertEqual(self.ignore.read_bytes(), before)
        self.ignore.write_bytes(before + b"\n# Added outside the manager\n")
        with self.assertRaisesRegex(ValueError, "Inspect the checkout again"):
            self.store.save(draft, repair_ignore=True)
        self.assertIn(b"Added outside", self.ignore.read_bytes())
        self.assertFalse(self.workflow.exists())
        self.assertEqual(self.store.list_profiles(), [])

    def test_wrong_project_separate_credentials_and_missing_states_have_no_writes(self):
        other = self.store.add_connection("Other workspace", "key-b")
        with self.assertRaisesRegex(ValueError, "could not confirm"):
            self.store.validate(self.draft(connection_id=other["id"]))
        with self.assertRaisesRegex(ValueError, "could not confirm"):
            self.store.validate(self.draft(linear_project="unrelated-project"))
        with self.assertRaisesRegex(ValueError, "Enter a Linear project URL"):
            self.store.validate(self.draft(linear_project="https://elsewhere.invalid/project/other"))
        with self.assertRaisesRegex(ValueError, "Linear denied this connection") as failure:
            self.store.add_connection("Unauthorized", "fixture-denied")
        self.assertNotIn("fixture-denied", str(failure.exception))
        mismatched = [{**row, "type": "completed"} if row["name"] == "In Review" else row for row in STATE_ROWS]
        self.linear.project["teams"] = connection([{"states": connection(STATE_ROWS)}, {"states": connection(mismatched)}])
        result = self.store.validate(self.draft())
        self.assertEqual(result["missing_states"], ["In Review"])
        self.assertEqual(result["name"], "Bakery")
        self.assertFalse(result["valid"])
        self.assertIsNone(result["validation"])
        with self.assertRaisesRegex(ValueError, "workflow states"):
            self.store.save(self.draft(), repair_ignore=True)
        self.assertFalse(self.workflow.exists())
        self.assertEqual(len(self.store.list_connections()), 2)

    def test_linked_checkout_and_invalid_advanced_settings_are_rejected(self):
        linked = self.root / "linked-bakery"
        self.git("-C", str(self.repo), "worktree", "add", "--detach", str(linked), "HEAD")
        with self.assertRaisesRegex(ValueError, "primary Git checkout"):
            self.store.inspect(str(linked))
        with self.assertRaisesRegex(ValueError, "automatic_verification"):
            self.store.validate(self.draft(delivery_policy={"completion": "merge"}))
        before = self.ignore.read_bytes()
        with self.assertRaisesRegex(ValueError, "regular file on the selected base"):
            self.store.save(self.checked(guidance=["missing.md"]), repair_ignore=True)
        self.assertEqual(self.ignore.read_bytes(), before)
        self.assertFalse(self.workflow.exists())

    def test_merge_profile_validates_and_saves_explicit_host_verification(self):
        check = {"stage": "qa", "steps": [{"label": "Test", "kind": "check", "argv": ["make", "test"]}]}
        draft = self.checked(delivery_policy={"completion": "merge"}, automatic_verification=check, guidance=["AGENTS.md"])
        result = self.store.save(draft, repair_ignore=True)
        self.assertEqual(result["delivery_policy"], {"completion": "merge"})
        self.assertEqual(result["automatic_verification"], check)
        env = {"SYMPHONY_STATE_HOME": str(self.state), "SYMPHONY_TEST_LINEAR_ENDPOINT": self.endpoint}
        loaded, _, _ = launcher.load_profile(self.store.profile_path(result["id"]), None, env, SOURCE)
        self.assertEqual(loaded["automatic_verification"], check)


if __name__ == "__main__":
    unittest.main()
