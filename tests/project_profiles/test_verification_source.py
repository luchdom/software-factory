"""Exercise the automatic verification checkout with real Git and subprocesses."""

import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import symphony_verify_source as verification


def git(workspace, *args):
    return subprocess.check_output(["git", "-C", str(workspace), *args], stdin=subprocess.DEVNULL)


def legacy_digest(workspace):
    """Reproduce the content-only manual verification fingerprint."""
    paths = git(workspace, "ls-files", "--cached", "--others", "--exclude-standard", "-z")
    digest = hashlib.sha256(git(workspace, "rev-parse", "HEAD"))
    for name in sorted(filter(None, paths.split(b"\0"))):
        path = workspace / os.fsdecode(name)
        if path.is_symlink():
            contents = os.fsencode(os.readlink(path))
        else:
            contents = path.read_bytes() if path.exists() else b"<deleted>"
        digest.update(name + b"\0" + hashlib.sha256(contents).digest())
    return digest.hexdigest()


class VerificationSourceTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="symphony-source-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.repo = self.root / "repo"
        self.workspace = self.root / "registered-worker"
        self.parent = self.root / "host-verification"
        self.repo.mkdir()
        self.parent.mkdir(mode=0o700)

        config = patch.dict(os.environ, {"GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull})
        config.start()
        self.addCleanup(config.stop)
        git(self.repo, "init", "--quiet", "--template=", "-b", "main")
        (self.repo / ".gitignore").write_text("/node_modules/\n/ignored/\n")
        (self.repo / "app.txt").write_text("committed\n")
        (self.repo / "tools").mkdir()
        (self.repo / "tools" / "remove.txt").write_text("remove me\n")
        git(self.repo, "add", ".")
        git(self.repo, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "Fixture")
        git(self.repo, "worktree", "add", "--quiet", "-b", "fixture-worker", str(self.workspace))
        self.file = self.workspace / "app.txt"

    def capture(self, digest=None):
        return verification.captured_checkout(self.workspace, self.parent, digest or verification.fingerprint(self.workspace))

    def test_copies_dirty_bytes_deletions_unignored_files_and_staged_index(self):
        self.file.write_text("staged\n")
        git(self.workspace, "add", "app.txt")
        contents = b"dirty\x00\xff\r\n"
        self.file.write_bytes(contents)
        self.file.chmod(0o755)
        shutil.rmtree(self.workspace / "tools")
        (self.workspace / "new file.txt").write_text("new source\n")
        (self.workspace / "internal-link").symlink_to("app.txt")
        (self.workspace / "node_modules").mkdir()
        (self.workspace / "node_modules" / "initial").write_text("worker-generated")
        staged = git(self.workspace, "ls-files", "--stage", "-z")

        source = verification.fingerprint(self.workspace)
        with self.capture(source) as (checkout, verified):
            self.assertEqual(verified, source)
            self.assertEqual(verification.fingerprint(checkout), source)
            self.assertEqual(git(checkout, "rev-parse", "HEAD"), git(self.workspace, "rev-parse", "HEAD"))
            self.assertEqual(git(checkout, "ls-files", "--stage", "-z"), staged)
            self.assertEqual(git(checkout, "rev-parse", "--show-toplevel").strip(), os.fsencode(checkout))
            self.assertTrue((checkout / ".git").is_dir())
            self.assertFalse((checkout / ".git").is_symlink())
            self.assertEqual((checkout / "app.txt").read_bytes(), contents)
            self.assertEqual((checkout / "app.txt").stat().st_mode & 0o777, 0o755)
            self.assertFalse((checkout / "tools").exists())
            self.assertEqual((checkout / "new file.txt").read_text(), "new source\n")
            self.assertEqual((checkout / "internal-link").read_bytes(), contents)
            self.assertNotEqual((checkout / "app.txt").stat().st_ino, self.file.stat().st_ino)
            self.assertFalse((checkout / "node_modules").exists())
            (checkout / "node_modules").mkdir()
            (checkout / "node_modules" / "compiled").write_text("host-generated")
            self.assertEqual((checkout / "node_modules" / "compiled").read_text(), "host-generated")

        self.assertFalse(checkout.exists())
        self.assertEqual(self.file.read_bytes(), contents)
        self.assertEqual(git(self.workspace, "ls-files", "--stage", "-z"), staged)
        self.assertFalse((self.workspace / "node_modules" / "compiled").exists())

    def test_live_edit_and_restore_cannot_change_what_the_host_subprocess_reads(self):
        self.file.write_text("authorized dirty source\n")
        baseline = self.file.read_bytes()
        digest = verification.fingerprint(self.workspace)
        check = (
            "import sys\n"
            "from pathlib import Path\n"
            'print("ready", flush=True)\n'
            "sys.stdin.readline()\n"
            'print(Path("app.txt").read_text(), end="")\n'
        )

        with self.capture(digest) as (checkout, verified):
            self.assertEqual(verified, digest)
            with subprocess.Popen(
                [sys.executable, "-c", check], cwd=checkout, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
            ) as child:
                self.assertEqual(child.stdout.readline(), "ready\n")
                self.file.write_text("different live bytes\n")
                self.assertNotEqual(verification.fingerprint(self.workspace), digest)
                try:
                    checked, _ = child.communicate("read\n", timeout=3)
                    self.assertEqual(child.returncode, 0)
                    self.assertEqual(checked.encode(), baseline)
                finally:
                    self.file.write_bytes(baseline)

        self.assertEqual(verification.fingerprint(self.workspace), digest)

    def test_refuses_changed_bytes_before_yielding_a_checkout(self):
        digest = verification.fingerprint(self.workspace)
        self.file.write_text("unexpected source\n")

        with self.assertRaises(verification.SourceChanged), self.capture(digest):
            self.fail("A checkout with a different digest was yielded.")
        self.assertEqual(list(self.parent.iterdir()), [])

    def test_refuses_index_drift_during_capture_with_unchanged_worktree_bytes(self):
        self.file.write_text("dirty source\n")
        digest = verification.fingerprint(self.workspace)
        previous_content = legacy_digest(self.workspace)
        install = verification._install_git

        def change_index(*args):
            install(*args)
            git(self.workspace, "add", "app.txt")
            self.assertEqual(legacy_digest(self.workspace), previous_content)
            self.assertNotEqual(verification.fingerprint(self.workspace), digest)

        with patch.object(verification, "_install_git", change_index):
            with self.assertRaises(verification.SourceChanged), self.capture(digest):
                self.fail("A changed worker index was overlooked.")

    def test_refuses_worker_file_drift_after_copying_but_before_verification(self):
        digest = verification.fingerprint(self.workspace)
        install = verification._install_git

        def change_source(*args):
            install(*args)
            self.file.write_text("changed after copying\n")

        with patch.object(verification, "_install_git", change_source):
            with self.assertRaises(verification.SourceChanged), self.capture(digest):
                self.fail("A worker file change during capture was overlooked.")

    def test_refuses_changes_to_private_source_or_index_after_checking(self):
        self.file.write_text("dirty source\n")

        with self.assertRaises(verification.SourceChanged), self.capture() as (checkout, _):
            (checkout / "new-source.py").write_text("created during verification\n")

        with self.assertRaises(verification.SourceChanged), self.capture() as (checkout, source):
            git(checkout, "add", "app.txt")
            self.assertEqual(legacy_digest(checkout), legacy_digest(self.workspace))
            self.assertNotEqual(verification.fingerprint(checkout), source)

        with self.assertRaises(verification.SourceChanged), self.capture() as (checkout, _):
            (checkout / "app.txt").chmod(0o755)

    def test_refuses_changes_to_private_git_metadata_that_would_hide_source_drift(self):
        digest = verification.fingerprint(self.workspace)
        with self.assertRaises(verification.SourceChanged), self.capture(digest) as (checkout, _):
            (checkout / "new-source.py").write_text("unreported generated source\n")
            excludes = checkout / ".git" / "info" / "exclude"
            excludes.parent.mkdir(exist_ok=True)
            excludes.write_text("/new-source.py\n")
            self.assertEqual(verification.fingerprint(checkout), digest)

        with self.assertRaises(verification.SourceChanged), self.capture(digest) as (checkout, _):
            source_index = git(self.workspace, "rev-parse", "--path-format=absolute", "--git-path", "index").strip()
            index = checkout / ".git" / "index"
            index.unlink()
            index.symlink_to(os.fsdecode(source_index))

    def test_rejects_a_tracked_path_that_is_also_a_parent_of_an_untracked_path(self):
        digest = verification.fingerprint(self.workspace)
        self.file.unlink()
        self.file.mkdir()
        (self.file / "nested.txt").write_text("inconsistent source\n")

        with self.assertRaises(verification.SourceUnavailable), self.capture(digest):
            self.fail("Conflicting source paths were accepted.")

    def test_rejects_escape_through_an_ignored_symlink(self):
        digest = verification.fingerprint(self.workspace)
        outside = self.root / "outside.txt"
        outside.write_text("outside the source\n")
        (self.workspace / "ignored").mkdir()
        (self.workspace / "ignored" / "escape").symlink_to(outside)
        (self.workspace / "link").symlink_to("ignored/escape")

        with self.assertRaises(verification.SourceUnavailable), self.capture(digest):
            self.fail("A source symlink escaped the workspace.")
        self.assertEqual(list(self.parent.iterdir()), [])

    def test_rejects_source_with_a_symlinked_parent_or_hardlink(self):
        baseline = verification.fingerprint(self.workspace)
        outside = self.root / "outside"
        outside.mkdir()
        (outside / "remove.txt").write_text("remove me\n")
        shutil.rmtree(self.workspace / "tools")
        (self.workspace / "tools").symlink_to(outside, target_is_directory=True)

        with self.assertRaises(verification.SourceUnavailable), self.capture(baseline):
            self.fail("A Git path crossed a symlinked directory.")

        (self.workspace / "tools").unlink()
        os.link(outside / "remove.txt", self.workspace / "linked-file.txt")
        with self.assertRaises(verification.SourceUnavailable), self.capture(baseline):
            self.fail("A source hardlink escaped the workspace.")

    def assert_fingerprint_changes(self, change):
        before = verification.fingerprint(self.workspace)
        legacy = legacy_digest(self.workspace)
        change()
        self.assertEqual(legacy_digest(self.workspace), legacy)
        self.assertNotEqual(verification.fingerprint(self.workspace), before)
        with self.assertRaises(verification.SourceChanged), self.capture(before):
            self.fail("A stale automatic fingerprint authorized a new checkout.")

    def test_fingerprint_distinguishes_chmod_with_identical_bytes(self):
        self.file.chmod(0o644)
        self.assert_fingerprint_changes(lambda: self.file.chmod(0o755))

    def test_fingerprint_distinguishes_symlink_target_from_identical_file_bytes(self):
        self.file.write_bytes(b"tools/remove.txt")

        def replace_with_link():
            self.file.unlink()
            self.file.symlink_to("tools/remove.txt")

        self.assert_fingerprint_changes(replace_with_link)

    def test_fingerprint_distinguishes_index_edits_without_worktree_edits(self):
        self.file.write_text("dirty source\n")
        self.assert_fingerprint_changes(lambda: git(self.workspace, "add", "app.txt"))

    def test_fingerprint_distinguishes_deletion_from_the_old_deleted_marker(self):
        self.file.write_bytes(b"<deleted>")
        self.assert_fingerprint_changes(self.file.unlink)

    def test_an_old_content_digest_cannot_authorize_automatic_capture(self):
        with self.assertRaises(verification.SourceChanged), self.capture(legacy_digest(self.workspace)):
            self.fail("The old content-only fingerprint was accepted for an automatic check.")

    def test_fingerprint_cli_prints_only_a_verified_sha256(self):
        command = [sys.executable, "-I", verification.__file__, "--fingerprint"]
        result = subprocess.run([*command, str(self.workspace)], capture_output=True, check=True, text=True, timeout=5)
        self.assertEqual(result.stdout, verification.fingerprint(self.workspace) + "\n")
        self.assertRegex(result.stdout, r"\A[0-9a-f]{64}\n\Z")
        self.assertEqual(result.stderr, "")

        symlink = self.root / "untrusted-alias"
        symlink.symlink_to(self.workspace, target_is_directory=True)
        result = subprocess.run([*command, str(symlink)], capture_output=True, text=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr, "")

    def test_fingerprint_limits_source_paths_source_bytes_and_scan_time(self):
        for limit in ("_MAX_ENTRIES", "_MAX_SOURCE_BYTES", "_MAX_GIT_OUTPUT", "_SCAN_SECONDS"):
            with self.subTest(limit=limit), patch.object(verification, limit, 0):
                with self.assertRaises(verification.SourceUnavailable):
                    verification.fingerprint(self.workspace)


if __name__ == "__main__":
    unittest.main()
