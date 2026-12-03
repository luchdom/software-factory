"""Exercise local manager authorization and durable handoff boundaries."""

from contextlib import ExitStack, closing
from http.client import HTTPConnection
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import socket
from socketserver import StreamRequestHandler, UnixStreamServer
import sqlite3
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import symphony_manager as manager
import symphony_project as launcher


def free_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


class Store:
    def __init__(self, root):
        self.root = root
        self.profiles = {
            project: {
                "id": project, "name": project.title(), "intake_owner": owner, "port": port,
                "connection_id": f"connection-{project}", "linear_project": f"board-{project}",
                "linear_id": f"linear-{project}", "delivery_policy": {"completion": "working-tree"},
            }
            for project, owner, port in (("alpha", "symphony", free_port()), ("beta", "external", free_port()))
        }
        self.connections = []

    def get_profile(self, project):
        return self.profiles[project]

    def validate(self, profile):
        return {"valid": True, "slug": profile["linear_project"], "id": profile["linear_id"]}

    def profile_path(self, project):
        return self.root / (project + ".json")

    def list_profiles(self):
        return list(self.profiles.values())

    def list_connections(self):
        return self.connections

    def add_connection(self, name, key):
        self.connections.append({"name": name, "id": "added"})


class FixtureManager(manager.ProjectManager):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.runners = {}
        self.events = []

    def slot_free(self, runtime):
        return runtime["project"] not in self.runners

    def register(self, runtime):
        self.events.append(("register", runtime["project"]))

    def launch(self, runtime):
        if self.runners:
            raise AssertionError("Two project runtimes would be active")
        self.events.append(("launch", runtime["project"]))
        self.runners[runtime["project"]] = {"lease": runtime["lease"], "intake": "paused", "ready": True, "run": None}

    def command(self, runtime, action, operation):
        self.events.append((action, runtime["project"]))
        self.runners[runtime["project"]]["intake"] = "paused" if action == "pause" else "enabled"

    def observe(self, runtime):
        if runtime["project"] not in self.runners:
            raise manager.ManagerError("The runner is unreachable.")
        state = self.runners[runtime["project"]]
        if state["lease"] != runtime["lease"]:
            raise manager.ManagerError("The runner has the wrong lease.")
        return state.copy()

    def require_identity(self, runtime):
        self.events.append(("verify", runtime["project"]))
        if runtime["project"] not in self.runners:
            raise manager.ManagerError("Process identity is unavailable.")
        return 99

    def stop_verified(self, runtime):
        state = self.observe(runtime)
        if not state["ready"] or state["intake"] != "paused":
            raise manager.ManagerError("The destination cannot start while this owner is working.")
        self.events.append(("stop", runtime["project"]))
        del self.runners[runtime["project"]]


class ProjectManagerTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="sf-manager-", dir="/tmp")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.default_state = self.root / "default"
        self.state = self.root / "state"
        self.private = self.state / "manager"
        self.control = self.state / "external-control/control.sock"
        self.env = {
            "SYMPHONY_STATE_HOME": str(self.state),
            "SYMPHONY_TEST_LINEAR_ENDPOINT": "http://127.0.0.1:49100/graphql",
            "SYMPHONY_TEST_EXTERNAL_PROJECT_ROOT": str(self.state / "external-projects"),
            "SYMPHONY_TEST_EXTERNAL_CONTROL_HOME": str(self.control.parent),
        }
        self.store = Store(self.private)
        stack = ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(patch.object(launcher, "default_state_home", return_value=self.default_state))
        stack.enter_context(patch.object(launcher, "runtime_command", return_value=["fake-runner"]))
        stack.enter_context(patch.object(launcher, "load_profile", side_effect=lambda path, *_: (self.store.get_profile(path.stem), "", "")))
        self.external = self.root / "fake-external"
        self.script = self.external / "project_intake.py"
        self.script.parent.mkdir(parents=True)
        self.script.write_text('import sys\nif sys.argv[1:] != ["manager-capabilities"]:\n    raise SystemExit(2)\nprint(\'{"managed_profiles":1}\')\n')
        self.control.parent.mkdir(parents=True, mode=0o700)
        self.capabilities = {"ok": True, "managed_profiles": 1}
        self.capability_requests = []
        fixture = self

        class Controller(StreamRequestHandler):
            def handle(self):
                fixture.capability_requests.append(json.loads(self.rfile.readline(1024)))
                self.wfile.write(json.dumps(fixture.capabilities).encode() + b"\n")

        controller = UnixStreamServer(str(self.control), Controller)
        self.addCleanup(controller.server_close)
        self.control.chmod(0o600)
        worker = threading.Thread(target=controller.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        worker.start()
        self.addCleanup(controller.shutdown)
        self.manager = FixtureManager(self.private, store=self.store, env=self.env, external_adapter=self.script)
        self.manager.port = 4200

    def mutate(self, route, **body):
        return self.manager.mutate(route, {"revision": self.manager.record["revision"], **body})

    def activate(self, project):
        self.mutate("activate", project=project)
        self.manager.advance()
        self.manager.advance()
        return self.manager.snapshot()["active"]

    def phase(self):
        return launcher.read_private_record(self.manager.authority)["phase"]

    def assert_preflight_rejection_keeps_intake_open(self, project, code):
        before = self.manager.snapshot()
        authority = launcher.read_private_record(self.manager.authority)
        events = self.manager.events.copy()
        with self.assertLogs(manager.LOG, "WARNING"), self.assertRaises(manager.ManagerError) as failure:
            self.mutate("activate", project=project)
        self.assertEqual(failure.exception.code, code)
        self.manager.advance()
        state = self.manager.snapshot()
        self.assertEqual(state["revision"], before["revision"])
        self.assertEqual(state["active"], before["active"])
        self.assertEqual(state["active"]["intake"], "enabled")
        self.assertIsNone(state["transition"])
        self.assertEqual(launcher.read_private_record(self.manager.authority), authority)
        self.assertFalse(any(event[0] in {"pause", "stop", "register", "launch"}
                             for event in self.manager.events[len(events):]))

    def test_stale_registrar_does_not_pause_current_project(self):
        self.activate("alpha")
        self.mutate("intake", project="alpha", action="resume")
        reads = len(self.capability_requests)
        self.script.write_text('raise SystemExit("invalid choice: manager-capabilities")\n')
        self.assert_preflight_rejection_keeps_intake_open("beta", "external_adapter_incompatible")
        self.assertEqual(len(self.capability_requests), reads)

    def test_stale_controller_does_not_pause_switch_to_either_owner(self):
        self.activate("alpha")
        self.mutate("intake", project="alpha", action="resume")
        for owner, result in (("external", {"ok": False}), ("symphony", {"ok": True, "managed_profiles": True})):
            with self.subTest(owner=owner):
                self.store.profiles["beta"]["intake_owner"] = owner
                self.capabilities = result
                self.assert_preflight_rejection_keeps_intake_open("beta", "external_controller_incompatible")
                self.assertEqual(self.capability_requests[-1], {"v": 1, "action": "capabilities"})

    def test_native_without_configured_external_does_not_probe_adapter(self):
        self.script.unlink()
        self.control.unlink()
        self.assertEqual(self.activate("alpha")["intake"], "paused")
        self.assertFalse(self.capability_requests)

    def test_destination_profile_lock_does_not_pause_current_project(self):
        self.activate("alpha")
        self.mutate("intake", project="alpha", action="resume")
        with ExitStack() as competing:
            launcher.acquire_lock(competing, self.manager.resources, "profile-beta")
            self.assert_preflight_rejection_keeps_intake_open("beta", "destination_in_use")

    def test_preflight_checks_new_port_even_for_same_profile(self):
        self.activate("alpha")
        self.mutate("intake", project="alpha", action="resume")
        with socket.socket() as competing:
            competing.bind(("127.0.0.1", 0))
            competing.listen()
            self.store.profiles["alpha"]["port"] = competing.getsockname()[1]
            self.assert_preflight_rejection_keeps_intake_open("alpha", "destination_in_use")

    def test_preflight_allows_verified_outgoing_slot_overlap(self):
        self.activate("alpha")
        active = self.manager.record["active"]
        with ExitStack() as outgoing, socket.socket() as listener:
            for name in ("profile-alpha", "linear-board-alpha", f"port-{active['port']}"):
                launcher.acquire_lock(outgoing, self.manager.resources, name)
            listener.bind(("127.0.0.1", active["port"]))
            listener.listen()
            self.mutate("activate", project="alpha")
        self.assertEqual(self.manager.snapshot()["transition"]["phase"], "pausing")
        self.assertIn(("verify", "alpha"), self.manager.events)

    def test_both_handoffs_pause_drain_release_then_select_and_verify(self):
        self.assertEqual(self.activate("alpha")["intake"], "paused")
        self.mutate("intake", project="alpha", action="resume")
        self.assertEqual(self.manager.snapshot()["active"]["intake"], "enabled")
        self.manager.runners["alpha"].update(ready=False, run={"active": True, "issue": "FIX-7", "phase": "review"})
        stale = self.manager.record["revision"]
        self.mutate("activate", project="beta")
        self.assertEqual(self.phase(), "switching")
        with self.assertRaisesRegex(manager.ManagerError, "Settings changed"):
            self.manager.mutate("intake", {"revision": stale, "project": "alpha", "action": "resume"})
        self.manager.advance()
        self.manager.advance()
        self.assertEqual(self.manager.snapshot()["transition"]["issue"], "FIX-7")
        self.assertEqual(self.manager.snapshot()["active"]["project"], "alpha")
        self.assertNotIn(("register", "beta"), self.manager.events)
        self.manager.runners["alpha"].update(ready=True, run=None)
        for _ in range(4):
            self.manager.advance()
        self.assertEqual(self.phase(), "active")
        self.assertEqual(self.manager.snapshot()["active"]["owner"], "external")
        self.assertEqual(self.manager.snapshot()["active"]["intake"], "paused")
        self.assertLess(self.manager.events.index(("stop", "alpha")), self.manager.events.index(("register", "beta")))
        self.mutate("intake", project="beta", action="resume")
        self.mutate("activate", project="alpha")
        for _ in range(5):
            self.manager.advance()
        self.assertEqual(self.manager.snapshot()["active"]["project"], "alpha")
        self.assertEqual(set(self.manager.runners), {"alpha"})
        self.assertLess(self.manager.events.index(("stop", "beta")), self.manager.events.index(("launch", "alpha"), 2))

    def test_cancel_drain_restores_previous_owner_paused(self):
        self.activate("alpha")
        self.manager.runners["alpha"].update(ready=False)
        self.mutate("activate", project="beta")
        self.manager.advance()
        self.manager.advance()
        switch = self.manager.snapshot()["transition"]
        self.assertTrue(switch["can_cancel"])
        self.mutate("cancel", id=switch["id"])
        self.assertEqual(self.phase(), "active")
        self.assertEqual(self.manager.snapshot()["active"]["intake"], "paused")
        self.assertNotIn(("launch", "beta"), self.manager.events)

    def test_destination_failure_keeps_last_identity_and_can_cancel(self):
        self.activate("alpha")
        self.mutate("activate", project="beta")
        private_detail = str(self.private / "private-registration-data")
        with patch.object(self.manager, "register", side_effect=OSError(private_detail)) as register:
            with self.assertLogs(manager.LOG, "WARNING") as logged:
                for _ in range(5):
                    self.manager.advance()
            register.assert_called_once()
        state = self.manager.snapshot()
        self.assertEqual(state["transition"]["phase"], "failed")
        self.assertEqual(state["active"]["project"], "alpha")
        self.assertFalse(state["active"]["available"])
        self.assertEqual(self.phase(), "recovering")
        diagnostic = state["last_error"]
        self.assertEqual(diagnostic["operation_id"], state["transition"]["id"])
        self.assertEqual(diagnostic["code"], "registration_unconfirmed")
        self.assertEqual(diagnostic["phase"], "prepare")
        self.assertIn(diagnostic["operation_id"], "\n".join(logged.output))
        self.assertNotIn(private_detail, json.dumps(state) + "\n".join(logged.output))
        self.mutate("cancel", id=state["transition"]["id"])
        self.assertEqual(self.phase(), "idle")
        self.assertEqual(self.activate("alpha")["intake"], "paused")

    def test_intake_failure_records_the_operation_without_replaying_or_changing_selection(self):
        self.activate("alpha")
        before = self.manager.snapshot()
        authority = launcher.read_private_record(self.manager.authority)
        private_detail = str(self.private / "private-provider-data")
        with patch.object(self.manager, "command", side_effect=OSError(private_detail)) as command:
            with self.assertLogs(manager.LOG, "INFO") as logged, self.assertRaises(manager.ManagerError) as failure:
                self.mutate("intake", project="alpha", action="resume")
            command.assert_called_once()
        after = self.manager.snapshot()
        diagnostic = after["last_error"]
        self.assertEqual(diagnostic["action"], "intake")
        self.assertEqual(diagnostic["operation_id"], failure.exception.operation_id)
        self.assertEqual(diagnostic["operation_id"], command.call_args.args[2])
        self.assertIn(diagnostic["operation_id"], "\n".join(logged.output))
        self.assertNotIn(private_detail, json.dumps(after) + "\n".join(logged.output))
        self.assertEqual(after["revision"], before["revision"])
        self.assertEqual(after["active"], before["active"])
        self.assertIsNone(after["transition"])
        self.assertEqual(launcher.read_private_record(self.manager.authority), authority)

    def test_restart_reauthenticates_surviving_runtime_without_duplicate_launch(self):
        self.activate("alpha")
        self.mutate("intake", project="alpha", action="resume")
        restarted = FixtureManager(self.private, store=self.store, env=self.env, external_adapter=self.script)
        restarted.runners = self.manager.runners
        restarted.port = 4200
        restarted.grant("recovering", restarted.record["active"])
        restarted.recover()
        self.assertEqual(self.phase(), "active")
        self.assertEqual(restarted.snapshot()["active"]["intake"], "paused")
        self.assertEqual(restarted.events, [("verify", "alpha"), ("pause", "alpha")])

    def test_idle_shutdown_releases_reservation_but_busy_shutdown_preserves_it(self):
        self.activate("alpha")
        self.manager.runners["alpha"].update(ready=False)
        self.manager.close()
        self.assertEqual(self.phase(), "recovering")
        self.assertIsNotNone(self.manager.record["active"])
        self.manager.runners["alpha"].update(ready=True)
        self.manager.close()
        self.assertEqual(self.phase(), "inactive")
        self.assertIsNone(self.manager.record["active"])

    def test_revision_changes_when_intake_changed_on_the_active_dashboard(self):
        self.activate("alpha")
        self.manager.runners["alpha"]["intake"] = "enabled"
        revision = self.manager.record["revision"]
        with self.assertRaisesRegex(manager.ManagerError, "Intake changed"):
            self.mutate("intake", project="alpha", action="pause")
        self.assertGreater(self.manager.record["revision"], revision)
        self.assertNotIn(("pause", "alpha"), self.manager.events)

    def telegram_source(self):
        source = self.state / "projects/alpha/.symphony/telegram.json"
        receiver = self.state / "telegram"
        token = "42:fake-private-token-for-manager-test"
        launcher.replace_private_record(source, {
            "chat_id": 7, "user_id": 7, "username": "fixture_bot", "shared_bot_token": token,
            "shared_receiver": str(receiver / "inbox.sock"),
        })
        return source, receiver, token

    def enroll_fixture_receiver(self, source, receiver):
        launcher.replace_private_record(receiver / "enrollment.json", {
            "directory": str(receiver), "source": str(source), "owner": 7, "chat": 7, "bot_id": 42,
        })

    def test_telegram_reuse_checks_original_enrollment_and_stages_change(self):
        self.activate("alpha")
        source, receiver, token = self.telegram_source()
        with self.assertRaisesRegex(ValueError, "enrolled"):
            self.mutate("telegram", profile="alpha")
        self.enroll_fixture_receiver(source, receiver)
        with patch.object(manager, "telegram_receiving", side_effect=AssertionError("Health must not run during a mutation.")):
            result = self.mutate("telegram", profile="alpha")
        self.assertTrue(result["telegram"]["staged"])
        self.assertFalse(result["telegram"]["available"])
        self.assertIn("saved for the next activation", result["telegram"]["message"])
        with patch.object(manager, "telegram_receiving", return_value=True):
            self.manager.refresh_telegram_health()
        staged = self.manager.snapshot()["telegram"]
        self.assertTrue(staged["staged"])
        self.assertFalse(staged["available"])
        self.assertIn("is online", staged["message"])
        self.assertEqual(self.manager.record["active"]["telegram_file"], "")
        self.assertNotIn(token, json.dumps(result))
        self.assertNotIn(str(source), json.dumps(result))

    def test_telegram_receiver_can_recover_without_losing_the_pairing(self):
        source, receiver, _token = self.telegram_source()
        self.enroll_fixture_receiver(source, receiver)
        self.mutate("telegram", profile="alpha")
        self.manager.refresh_telegram_health()
        status = self.manager.snapshot()["telegram"]
        self.assertTrue(status["configured"])
        self.assertFalse(status["available"])
        self.assertIn("unavailable", status["message"])
        self.assertEqual(self.activate("alpha")["intake"], "paused")
        revision = self.manager.snapshot()["revision"]
        database = receiver / "updates.sqlite3"
        endpoint = receiver / "inbox.sock"
        successful_poll = int(time.time())
        with closing(sqlite3.connect(database)) as db, db:
            db.execute("CREATE TABLE cursor (id INTEGER PRIMARY KEY, last_poll INTEGER)")
            db.execute("INSERT INTO cursor VALUES (1, ?)", (successful_poll - 60,))
        database.chmod(0o600)
        with patch.object(manager, "TELEGRAM_HEALTH_INTERVAL", 0):
            with socket.socket(socket.AF_UNIX) as listener:
                listener.bind(str(endpoint))
                endpoint.chmod(0o600)
                listener.listen(8)
                self.manager.refresh_telegram_health()
                self.assertFalse(self.manager.snapshot()["telegram"]["available"])
                with closing(sqlite3.connect(database)) as db, db:
                    db.execute("UPDATE cursor SET last_poll=? WHERE id=1", (successful_poll,))
                self.manager.refresh_telegram_health()
                self.assertTrue(self.manager.snapshot()["telegram"]["available"])
            # A stopped service can leave its socket inode and a fresh poll behind.
            self.assertTrue(endpoint.is_socket())
            self.manager.refresh_telegram_health()
            stopped = self.manager.snapshot()["telegram"]
            self.assertFalse(stopped["available"])
            self.assertEqual(stopped["profile"], "alpha")
            endpoint.unlink()
            with socket.socket(socket.AF_UNIX) as listener:
                listener.bind(str(endpoint))
                endpoint.chmod(0o600)
                listener.listen(8)
                self.manager.refresh_telegram_health()
                recovered = self.manager.snapshot()
                self.assertTrue(recovered["telegram"]["available"])
                self.assertEqual(recovered["telegram"]["profile"], "alpha")
                self.assertEqual(recovered["revision"], revision)

    def test_interlock_blocks_both_start_orders_and_unfinished_manager_after_exit(self):
        locks = self.manager.locks
        resources = self.manager.resources
        with ExitStack() as direct:
            launcher.direct_launch_guard(direct, locks)
            with ExitStack() as managed, self.assertRaises(ValueError):
                manager.reserve(managed, locks, self.private, resources)
        with ExitStack() as managed:
            manager.reserve(managed, locks, self.private, resources)
            with ExitStack() as direct, self.assertRaises(ValueError):
                launcher.direct_launch_guard(direct, locks)
            self.manager.grant("idle")
        with ExitStack() as direct, self.assertRaisesRegex(ValueError, "manager owns"):
            launcher.direct_launch_guard(direct, locks)
        self.manager.grant("inactive")
        with ExitStack() as direct:
            launcher.direct_launch_guard(direct, locks)

    def test_reservation_checks_legacy_locks_and_only_exempts_tracked_recovery_child(self):
        locks = self.manager.locks
        resources = self.manager.resources
        with ExitStack() as legacy:
            launcher.acquire_lock(legacy, resources, "profile-alpha")
            with ExitStack() as managed, self.assertRaisesRegex(ValueError, "directly launched"):
                manager.reserve(managed, locks, self.private, resources)
            runtime = self.manager.record_runtime(self.store.get_profile("alpha"), self.store.profile_path("alpha"))
            self.manager.update(active=runtime)
            self.manager.grant("recovering", runtime)
            with ExitStack() as managed:
                manager.reserve(managed, locks, self.private, resources)
                with ExitStack() as direct, self.assertRaises(ValueError):
                    launcher.direct_launch_guard(direct, locks)

    def test_managed_launcher_checks_exact_grant_and_starts_paused_using_selected_key(self):
        state = self.state / "projects/alpha"
        project = {
            "id": "alpha", "intake_owner": "symphony", "port": 4121,
            "linear_project": "board-alpha", "state_root": str(state),
        }
        runtime = self.manager.record_runtime(self.store.get_profile("alpha"), self.store.profile_path("alpha"))
        env = {**self.env, "SYMPHONY_MANAGER_LEASE": runtime["lease"], "LINEAR_API_KEY": "selected-fixture",
               "SYMPHONY_MANAGER_AUTHORITY": str(self.manager.authority)}
        settings = {"tracker": {"provider": {"endpoint": self.env["SYMPHONY_TEST_LINEAR_ENDPOINT"], "api_key": "$LINEAR_API_KEY"}}}
        saved = state / ".symphony/operator-state.json"
        launcher.replace_private_record(saved, {"paused": False, "holds": {"issue": {"reason": "example"}}})
        with patch.object(launcher, "bind_state"), patch.object(launcher, "check_port"), patch.object(launcher, "launch_snapshot", return_value=0) as spawn:
            self.manager.grant("active", runtime)
            with self.assertRaisesRegex(ValueError, "authorize"):
                launcher.start(project, "fixture", "", settings, env)
            self.manager.grant("starting", runtime)
            self.assertEqual(launcher.start(project, "fixture", "", settings, env), 0)
            self.assertEqual(spawn.call_args.args[6]["LINEAR_API_KEY"], "selected-fixture")
            self.assertNotIn("selected-fixture", json.dumps(spawn.call_args.args[4]))
        self.assertEqual(launcher.read_private_record(saved), {"paused": True, "holds": {"issue": {"reason": "example"}}})

    def test_local_http_guards_and_secret_free_status(self):
        with ThreadingHTTPServer(("127.0.0.1", 0), manager.Handler) as server:
            server.manager = self.manager
            self.manager.port = server.server_port
            thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
            thread.start()
            try:
                port = server.server_port

                def exchange(method, path, body=None, **headers):
                    connection = HTTPConnection("127.0.0.1", port, timeout=3)
                    try:
                        connection.request(method, path, json.dumps(body) if body is not None else None, headers)
                        response = connection.getresponse()
                        return response.status, dict(response.getheaders()), response.read()
                    finally:
                        connection.close()

                def request(method, action, body=None, **headers):
                    status, _, payload = exchange(method, manager.PREFIX + action, body, **headers)
                    return status, json.loads(payload)

                self.assertEqual(exchange("GET", "/settings?tab=telegram")[0], 200)
                with self.manager.lock:
                    status, state = request("GET", "state")
                self.assertEqual(status, 200)
                exposed = json.dumps(state)
                self.assertNotIn("lease", exposed)
                self.assertEqual(request("GET", "state", Host="another.example")[0], 403)
                good = {"Content-Type": "application/json", "Origin": self.manager.origin, "X-Symphony-CSRF": state["csrf"]}
                body = {"revision": state["revision"], "name": "Fixtures", "key": "sensitive-fixture-value"}
                self.assertEqual(request("POST", "connections", body, **{**good, "Origin": "http://forged.example"})[0], 403)
                self.assertEqual(request("POST", "connections", body, **{**good, "X-Symphony-CSRF": "bad"})[0], 403)
                self.assertFalse(self.store.connections)
                status, result = request("POST", "connections", body, **good)
                self.assertEqual(status, 200)
                self.assertNotIn(body["key"], json.dumps(result))
                self.assertEqual(result["state"]["connections"], [{"id": "added", "name": "Fixtures"}])
                self.assertEqual(request("POST", "connections", body, **good)[0], 409)
                self.manager.adapter_script = self.root / "missing-adapter.py"
                revision = result["state"]["revision"]
                with self.assertLogs(manager.LOG, "WARNING") as logged:
                    status, rejected = request("POST", "activate", {"revision": revision, "project": "beta"}, **good)
                self.assertEqual(status, 400)
                status, state = request("GET", "state")
                self.assertEqual(status, 200)
                self.assertEqual(state["revision"], revision)
                self.assertIsNone(state["active"])
                self.assertIsNone(state["transition"])
                diagnostic = state["last_error"]
                self.assertEqual(diagnostic["code"], "external_adapter_missing")
                self.assertEqual(diagnostic["operation_id"], rejected["error"]["operation_id"])
                logs = "\n".join(logged.output)
                self.assertIn(diagnostic["operation_id"], logs)
                self.assertIn("outcome=rejected", logs)
                restarted = FixtureManager(self.private, store=self.store, env=self.env, external_adapter=self.script)
                self.assertEqual(restarted.snapshot()["last_error"], diagnostic)

                self.manager.adapter_script = self.script
                active = self.activate("alpha")
                dashboard_origin = active["dashboard"].removesuffix("/")
                status, headers, _ = exchange("GET", "/settings?tab=telegram")
                self.assertEqual((status, headers["Location"]), (303, dashboard_origin + "/settings?tab=telegram"))
                status, headers, _ = exchange("GET", manager.PREFIX + "state", Origin=dashboard_origin)
                self.assertEqual((status, headers["Access-Control-Allow-Origin"]), (200, dashboard_origin))
                preflight = {"Origin": dashboard_origin, "Access-Control-Request-Method": "POST",
                             "Access-Control-Request-Headers": "content-type,x-symphony-csrf"}
                status, headers, _ = exchange("OPTIONS", manager.PREFIX + "connections", **preflight)
                self.assertEqual((status, headers["Access-Control-Allow-Origin"]), (204, dashboard_origin))
                self.assertEqual(exchange("OPTIONS", manager.PREFIX + "connections", **{
                    **preflight, "Origin": "http://127.0.0.1:9876",
                })[0], 403)
                body["revision"] = self.manager.record["revision"]
                dashboard_headers = {**good, "Origin": dashboard_origin}
                self.assertEqual(request("POST", "connections", body, **dashboard_headers)[0], 200)
                self.manager.latest = None
                self.assertEqual(request("GET", "state", Origin=dashboard_origin)[0], 403)
                self.assertEqual(request("POST", "connections", body, **dashboard_headers)[0], 403)
            finally:
                server.shutdown()
                thread.join()


if __name__ == "__main__":
    unittest.main()
