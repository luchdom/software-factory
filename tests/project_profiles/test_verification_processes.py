"""Verify local command lifetime with actual detached subprocess groups."""

import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from types import SimpleNamespace
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
sys.path.insert(0, str(SCRIPTS))
import symphony_verify as verification


EXECUTOR = """
import json, os, signal, sys, time
sys.path.insert(0, sys.argv[1])
from symphony_verify import execute
stopped = False
def stop(*_):
    global stopped
    stopped = True
signal.signal(signal.SIGTERM, stop)
result = execute(sys.argv[3:], os.getcwd(), os.environ, time.monotonic() + float(sys.argv[2]),
                 True, lambda: stopped)
print(json.dumps(result), flush=True)
"""

DETACHED_TREE = """
const fs = require("node:fs");
const {spawn} = require("node:child_process");
const [root, name, mode] = process.argv.slice(2);
const roles = {step: "server", server: "browser"};
if (roles[name]) {
  spawn(process.execPath, [__filename, root, roles[name], mode], {detached: true, stdio: "inherit"});
}
if (name === "browser") {
  process.on("SIGTERM", () => {
    fs.writeFileSync(root + "/browser-term", "TERM");
    if (mode === "graceful") {
      setTimeout(() => {
        fs.writeFileSync(root + "/browser-drained", "stopped normally");
        process.exit(0);
      }, 650);
    }
  });
}
fs.writeFileSync(root + "/" + name + ".pid", String(process.pid));
setInterval(() => {
  if (fs.existsSync(root + "/fixture-cleanup")) process.exit(0);
}, 25);
"""


class VerificationProcessesTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def start_tree(self, *, seconds=8, mode="graceful"):
        node = shutil.which("node")
        if node is None:
            self.skipTest("Node is needed for the POS detached process fixture")
        script = self.root / "detached.cjs"
        script.write_text(DETACHED_TREE)

        owner = subprocess.Popen(
            [sys.executable, "-I", "-B", "-c", EXECUTOR, str(SCRIPTS), str(seconds),
             node, str(script), str(self.root), "step", mode],
            cwd=self.root, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        self.addCleanup(self.finish_tree, owner)
        deadline = time.monotonic() + 4
        while not (self.root / "browser.pid").is_file():
            if owner.poll() is not None or time.monotonic() >= deadline:
                self.fail("detached fixture did not start")
            time.sleep(0.01)
        return owner

    def finish_tree(self, owner):
        # A broken supervisor still leaves the disposable fixture a way to exit.
        (self.root / "fixture-cleanup").touch()
        if owner.stdin is not None:
            owner.stdin.close()
            owner.stdin = None
        try:
            owner.communicate(timeout=6)
        except subprocess.TimeoutExpired:
            owner.terminate()
            owner.communicate(timeout=5)

    def result(self, owner):
        owner.wait(timeout=8)
        output, error = owner.communicate(timeout=1)
        self.assertEqual(owner.returncode, 0, error.decode(errors="replace"))
        return json.loads(output)

    def step_pids(self):
        return [int((self.root / f"{role}.pid").read_text()) for role in ("step", "server", "browser")]

    def assert_stopped(self, pids):
        self.assertEqual(verification._process_table(pids), {})

    def test_owner_eof_stops_nested_detached_groups_gracefully_and_leaves_unrelated_process_alive(self):
        sentinel = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(20)"], start_new_session=True,
            stdin=subprocess.DEVNULL,
        )
        self.addCleanup(self.stop_sentinel, sentinel)
        owner = self.start_tree()
        pids = self.step_pids()
        self.assertEqual([os.getpgid(pid) for pid in pids], pids)

        owner.stdin.close()
        owner.stdin = None
        result = self.result(owner)
        self.assertEqual((result["status"], result["code"]), ("interrupted", 125))
        self.assertTrue((self.root / "browser-drained").is_file())
        self.assert_stopped(pids)
        self.assertIsNone(sentinel.poll())

    @staticmethod
    def stop_sentinel(sentinel):
        if sentinel.poll() is None:
            sentinel.terminate()
        sentinel.wait(timeout=3)

    def test_supervisor_signal_force_stops_a_detached_process_that_ignores_term(self):
        owner = self.start_tree(mode="ignore")
        pids = self.step_pids()
        started = time.monotonic()
        owner.terminate()
        result = self.result(owner)
        self.assertEqual((result["status"], result["code"]), ("interrupted", 125))
        self.assertTrue((self.root / "browser-term").is_file())
        self.assertGreaterEqual(time.monotonic() - started, 3)
        self.assert_stopped(pids)

    def test_deadline_cleans_up_live_detached_groups(self):
        owner = self.start_tree(seconds=2)
        pids = self.step_pids()
        result = self.result(owner)
        self.assertEqual((result["status"], result["code"]), ("timed_out", 124))
        self.assertTrue((self.root / "browser-drained").is_file())
        self.assert_stopped(pids)

    def test_between_steps_eof_deadline_or_cancellation_never_launches_the_next_command(self):
        marker = self.root / "unexpected-step"
        command = [sys.executable, "-c", "from pathlib import Path; import sys; Path(sys.argv[1]).touch()", str(marker)]
        read_end, write_end = os.pipe()
        with os.fdopen(read_end, "rb") as reader, os.fdopen(write_end, "wb") as writer:
            with patch.object(verification.sys, "stdin", reader):
                deadline = time.monotonic() + 10
                result = verification.execute(["/usr/bin/true"], self.root, os.environ, deadline, False, lambda: False)
                self.assertEqual((result["status"], result["code"]), ("completed", 0))
                with patch.object(verification.subprocess, "Popen", side_effect=AssertionError("unexpected launch")) as launch:
                    with patch.object(verification.time, "monotonic", return_value=deadline):
                        result = verification.execute(command, self.root, os.environ, deadline, False, lambda: False)
                    self.assertEqual((result["status"], result["code"]), ("timed_out", 124))
                    result = verification.execute(command, self.root, os.environ, deadline, False, lambda: True)
                    self.assertEqual((result["status"], result["code"]), ("interrupted", 125))
                    writer.close()
                    result = verification.execute(command, self.root, os.environ, deadline, False, lambda: False)
                    self.assertEqual((result["status"], result["code"]), ("interrupted", 125))
                    launch.assert_not_called()
                self.assertFalse(marker.exists())

    def test_without_waitid_the_leader_stays_unreaped_until_cleanup_and_returns_its_real_status(self):
        waitid = getattr(verification.os, "waitid", None)
        if waitid is not None:
            del verification.os.waitid
            self.addCleanup(setattr, verification.os, "waitid", waitid)

        terminate = verification.terminate_group

        def observe_cleanup(child, observed):
            try:
                self.assertIsNone(child.returncode)
                row = subprocess.check_output(
                    ["/bin/ps", "-p", str(child.pid), "-o", "pid=,ppid=,pgid=,stat="],
                    text=True,
                )
                pid, parent, group, state = row.split()
                self.assertEqual((int(pid), int(parent), int(group)), (child.pid, os.getpid(), child.pid))
                self.assertTrue(state.startswith("Z"))
            finally:
                terminate(child, observed)

        read_end, write_end = os.pipe()
        with os.fdopen(read_end, "rb") as reader, os.fdopen(write_end, "wb"):
            with patch.object(verification.sys, "stdin", reader):
                with patch.object(verification, "terminate_group", side_effect=observe_cleanup) as cleanup:
                    for source, expected in [
                        ("print('checkpoint'); raise SystemExit(23)", 23),
                        ("import os, signal; os.kill(os.getpid(), signal.SIGTERM)", -signal.SIGTERM),
                    ]:
                        result = verification.execute(
                            [sys.executable, "-c", source], self.root, os.environ,
                            time.monotonic() + 5, True, lambda: False,
                        )
                        self.assertEqual((result["status"], result["code"]), ("completed", expected))
                        if expected == 23:
                            self.assertEqual(result["output"], "checkpoint\n")
                    self.assertEqual(cleanup.call_count, 2)

    def test_detached_pid_with_a_replaced_start_time_is_not_signalled(self):
        child = SimpleNamespace(pid=100)
        remembered = {101: (1, 101, "old identity")}
        replacement = {101: (1, 101, "new identity")}
        with patch.object(verification, "_process_table", return_value=replacement):
            with patch.object(verification.os, "kill") as send:
                verification._signal_detached(child, remembered, signal.SIGKILL, set())
                send.assert_not_called()

    def test_group_permission_error_only_resolves_when_no_live_group_member_remains(self):
        child = SimpleNamespace(pid=100)
        with patch.object(verification.os, "killpg", side_effect=PermissionError):
            with patch.object(verification, "_process_table", return_value={}):
                verification._signal_group(child, signal.SIGTERM)
            with patch.object(verification, "_process_table", return_value={101: (1, 100, "live")}):
                with self.assertRaises(PermissionError):
                    verification._signal_group(child, signal.SIGTERM)


if __name__ == "__main__":
    unittest.main()
