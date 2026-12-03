"""Publication guards and the identity of public review receipts."""
from datetime import datetime, timezone
from io import BytesIO
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import symphony_github as gh
import symphony_publish as publish
import symphony_reviews as reviews


class NativePublication(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.tree = self.root / "checkout"
        remote = self.root / "origin.git"
        def run(*args, cwd=self.root):
            return subprocess.check_output(["git", *args], cwd=cwd, text=True, stderr=subprocess.PIPE).strip()
        run("init", "-q", "-b", "main", str(self.tree))
        self.git = lambda *args: run(*args, cwd=self.tree)
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("commit", "--allow-empty", "-qm", "Base")
        self.parent = self.git("rev-parse", "HEAD")
        run("clone", "--bare", str(self.tree), str(remote))
        self.git("remote", "add", "origin", str(remote))
        (self.tree / "feature").write_text("verified change")
        self.git("add", ".")
        self.git("commit", "-qm", "Issue")
        self.head = self.git("rev-parse", "HEAD")
        self.source = self.git("rev-parse", "HEAD^{tree}")
        self.branch = "codex/unit/eng-1"
        self.job = {"base": self.parent, "head": self.head, "tree": self.source, "identifier": "ENG-1", "title": "Add feature"}
        self.project = {"base_branch": "main", "origin": str(remote)}
        self.registered = {"workspace": str(self.tree), "base": self.parent, "branch": self.branch}
        self.provider = Mock(host="github.com")
        self.provider.name = "example/repo"
        self.row = dict(number=12, url="https://github.com/example/repo/pull/12", isCrossRepository=False,
                        headRefName=self.branch, headRefOid=self.head, baseRefName="main", state="OPEN",
                        mergeable="MERGEABLE", mergeStateStatus="CLEAN", statusCheckRollup=[])
        self.provider.required_checks.return_value = []
        self.provider.pull.return_value = self.row

    def advance(self, **opts):
        return publish.advance(self.project, self.job, self.registered, self.provider, **opts)

    def test_observation_rejects_unmerged_or_wrong_revisions(self):
        with self.assertRaisesRegex(gh.LandingError, "without a confirmed merge"):
            self.advance(observe=True)
        for change in ({"headRefOid": self.parent}, {"url": "https://other.invalid"}, {"isCrossRepository": True}):
            self.provider.pull.return_value = {**self.row, **change}
            with self.subTest(change=change), self.assertRaisesRegex(gh.LandingError, "no longer matches"):
                self.advance()
        self.provider.pull.return_value = {**self.row, "state": "MERGED", "mergeCommit": {"oid": self.head}}
        self.provider.contains_tree.return_value = False
        with self.assertRaisesRegex(gh.LandingError, "target history"):
            self.advance()
        self.provider.merge.assert_not_called()

    def test_a_moved_target_or_a_different_push_remote_cannot_receive_the_unverified_tree(self):
        self.provider.pull.return_value = None
        self.git("commit", "--allow-empty", "-qm", "Independent change")
        self.git("push", "origin", "HEAD:main")
        with self.assertRaisesRegex(gh.LandingError, "target branch changed"):
            self.advance()
        self.git("remote", "set-url", "--push", "origin", str(self.root / "other"))
        with self.assertRaisesRegex(gh.LandingError, "destinations"):
            self.advance()
        self.provider.create.assert_not_called()

    def test_a_required_check_can_wait_or_fail_and_merge_is_pinned_to_the_reviewed_head(self):
        self.git("push", "origin", f"{self.head}:refs/heads/{self.branch}")
        self.provider.required_checks.return_value = [{"name": "tests", "bucket": "pending"}]
        self.assertEqual(self.advance()["status"], "waiting")
        self.provider.required_checks.return_value = [{"name": "tests", "bucket": "fail"}]
        with self.assertRaisesRegex(gh.LandingError, "tests failed"):
            self.advance()
        self.provider.required_checks.return_value = [{"name": "tests", "bucket": "pass"}]
        self.provider.method.return_value = "squash"
        self.assertEqual(self.advance()["status"], "progress")
        self.provider.merge.assert_called_once_with(12, self.head, "squash")
        self.provider.reset_mock()
        self.provider.pull.side_effect = [self.row, {**self.row, "reviewDecision": "CHANGES_REQUESTED"}]
        self.assertEqual(self.advance()["status"], "waiting")
        self.provider.merge.assert_not_called()

    def test_required_checks_distinguish_pending_failing_and_unavailable_cli_responses(self):
        provider = gh.GitHub(self.tree, "https://github.com/example/repo")
        row = {**self.row, "statusCheckRollup": [{"name": "tests"}]}
        for code, bucket in [(8, "pending"), (1, "fail"), (0, "pass")]:
            checks = [{"name": "tests", "bucket": bucket}]
            result = subprocess.CompletedProcess([], code, json.dumps(checks).encode(), b"")
            with patch.object(gh, "_command", return_value=result):
                self.assertEqual(provider.required_checks(row), checks)
        with patch.object(gh, "_command", return_value=subprocess.CompletedProcess([], 1, b"", b"network error")):
            with self.assertRaises(gh.ServiceUnavailable):
                provider.required_checks(row)

    def test_inherited_or_superseded_child_responses_cannot_approve_a_revision(self):
        first, last = str(uuid.uuid4()), str(uuid.uuid4())
        def event(kind, turn, message=None):
            payload = {"type": kind, "turn_id": turn, "last_agent_message": message}
            return (json.dumps({"timestamp": datetime.now(timezone.utc).isoformat(), "type": "event_msg", "payload": payload}) + "\n").encode()
        old = event("task_started", first) + event("task_complete", first, "old approval")
        self.assertIsNone(reviews.latest_public_result(BytesIO(old), 2))
        last_result = reviews.latest_public_result(BytesIO(old + event("task_started", last)), 0)
        self.assertEqual(last_result[1:], (last, None))
        with self.assertRaisesRegex(gh.LandingError, "unexpected rollout path"):
            reviews.checked_file(self.root, self.root / "outside.jsonl", first)
        with self.assertRaisesRegex(gh.LandingError, "session index"):
            reviews.verify(self.root, self.tree, {"thread": first})


if __name__ == "__main__":
    unittest.main()
