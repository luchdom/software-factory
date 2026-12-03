#!/usr/bin/env python3
"""Local project setup and ownership handoff for Symphony profiles."""

from __future__ import annotations

import argparse
from contextlib import ExitStack, closing
from http.client import HTTPConnection, HTTPException
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import logging
from pathlib import Path
import os
import re
import secrets
import signal
import socket
import sqlite3
import stat
import subprocess
import sys
import threading
import time
from urllib.parse import parse_qs, urlsplit

import symphony_project as launcher
from symphony_github import LandingError, repo_name
from symphony_manager_profiles import ProfileStore


LOG = logging.getLogger("symphony.manager")
PREFIX = "/api/manager/v1/"
OPERATOR = "/api/operator/v1/"
ACTIONS = {"inspect", "validate", "connections", "rename-connection", "save", "activate", "cancel", "intake", "telegram"}
ASSETS = {
    "factory.css": "text/css", "issue-drawer.css": "text/css",
    "workflow.js": "text/javascript", "components.js": "text/javascript",
    "manager-ui.js": "text/javascript", "manager.js": "text/javascript",
}
RESP_MAX = 1_048_576
REQ_MAX = 65_536
TELEGRAM_HEALTH_INTERVAL = 2
TELEGRAM_HEALTH_EXPIRY = 6
DIAGNOSTICS = {
    "activation_validation_failed": "The saved project could not pass activation checks. Review its repository and Linear settings.",
    "destination_in_use": "The destination profile or port is already in use.",
    "destination_start_failed": "The destination did not start. Review its settings, then cancel and retry.",
    "github_access_unconfirmed": "GitHub access is unavailable for automatic merge. Check the selected profile.",
    "inactive_project": "The selected project changed. Refresh intake before trying again.",
    "invalid_settings": "The requested settings could not be applied. Check the current project configuration.",
    "linear_project_unconfirmed": "Recheck the saved Linear project and required workflow states before activation.",
    "manager_unavailable": "The manager could not confirm this operation.",
    "external_adapter_incompatible": "Update the External controller adapter before activation.",
    "external_adapter_missing": "Install the managed External controller adapter before activation.",
    "external_controller_incompatible": "Restart the external controller with the updated adapter before activation.",
    "external_controller_unavailable": "Start the managed external controller before activation.",
    "outgoing_unconfirmed": "The outgoing owner has not confirmed its state.",
    "recovery_required": "Recover the last active project and check its work before switching.",
    "registration_unconfirmed": "The selected owner could not confirm paused registration.",
    "stale_revision": "Settings changed. Refresh and try again.",
    "stale_switch": "This switch is no longer safe to cancel.",
    "switch_in_progress": "Finish or cancel the current switch before activating another project.",
}


class ManagerError(ValueError):
    def __init__(self, message, code="manager_unavailable", status=503, *, operation_id=None):
        super().__init__(message)
        self.code = code
        self.status = status
        self.operation_id = operation_id


def local_json(port, path, token=None, body=None):
    connection = HTTPConnection("127.0.0.1", port, timeout=3)
    headers = {"Authorization": f"Bearer {token}"} if token else {}
    if body is not None:
        headers["Content-Type"] = "application/json"
    try:
        connection.request("POST" if body is not None else "GET", path,
                           json.dumps(body) if body is not None else None, headers)
        response = connection.getresponse()
        payload = response.read(RESP_MAX + 1)
        value = json.loads(payload) if len(payload) <= RESP_MAX else None
        if not isinstance(value, dict):
            raise ValueError()
        return response.status, value
    except (OSError, HTTPException, ValueError) as error:
        raise ManagerError("The runner has not confirmed its state.") from error
    finally:
        connection.close()


def check_private_socket(path):
    info = path.lstat()
    parent = path.parent.stat()
    if (not stat.S_ISSOCK(info.st_mode) or path.resolve() != path or info.st_uid != os.getuid()
            or parent.st_uid != os.getuid() or (info.st_mode | parent.st_mode) & 0o077):
        raise ValueError("Expected a private local socket.")


def private_socket_json(path, body):
    try:
        check_private_socket(path)
        with socket.socket(socket.AF_UNIX) as connection:
            connection.settimeout(3)
            connection.connect(str(path))
            connection.sendall(json.dumps(body).encode() + b"\n")
            with connection.makefile("rb") as stream:
                payload = stream.readline(65_537)
        value = json.loads(payload, object_pairs_hook=launcher.profile_object) if len(payload) <= 65_536 else None
        if not isinstance(value, dict) or value.get("ok") is not True:
            raise ValueError()
        return value
    except (OSError, ValueError, RecursionError) as error:
        raise ManagerError("The external controller has not confirmed its state.") from error


def live_process(pid, identity):
    return bool(pid and identity and launcher.process_identity(pid) == identity)


def enrolled_receiver(source):
    try:
        credentials = launcher.read_private_record(source) or {}
        receiver = launcher.physical_path(credentials.get("shared_receiver"), "Shared Telegram receiver")
        token = credentials.get("shared_bot_token")
        bot = re.fullmatch(r"([1-9][0-9]*):[A-Za-z0-9_-]{20,200}", token) if isinstance(token, str) else None
        chat = credentials.get("chat_id")
        if (receiver.name != "inbox.sock" or not bot or type(chat) is not int or chat <= 0
                or chat != credentials.get("user_id") or not credentials.get("username")):
            return None
        binding = launcher.read_private_record(receiver.parent / "enrollment.json")
        if binding == {
            "source": str(source), "bot_id": int(bot[1]), "chat": chat, "owner": chat, "directory": str(receiver.parent),
        }:
            return receiver
    except (OSError, ValueError, RecursionError):
        pass
    return None


def telegram_receiving(source):
    receiver = enrolled_receiver(source)
    if receiver is None:
        return False
    try:
        check_private_socket(receiver)
        # A crash can leave the socket file behind. Opening and closing the
        # connection confirms a listener without sending any inbox request.
        with socket.socket(socket.AF_UNIX) as probe:
            probe.settimeout(0.2)
            probe.connect(str(receiver))
        database = receiver.parent / "updates.sqlite3"
        info = database.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or info.st_nlink != 1 or info.st_mode & 0o077):
            return False
        # Use the same read-only cursor and freshness window as receiver status.
        with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True, timeout=0.2)) as db:
            last = db.execute("SELECT last_poll FROM cursor WHERE id=1").fetchone()
        return bool(last and type(last[0]) is int and 0 <= time.time() - last[0] < 50)
    except (OSError, ValueError, sqlite3.Error):
        return False


def load_manager_record(root):
    saved = launcher.read_private_record(root / "manager.json")
    if saved is None:
        return {"revision": 0, "active": None, "pending": None, "telegram": None}
    if type(saved.get("revision")) is not int or not {"active", "pending", "telegram"} <= saved.keys():
        raise ValueError("The private manager record needs recovery.")
    pending = saved["pending"]
    if pending is not None and (not isinstance(pending, dict) or not isinstance(pending.get("runtime"), dict)
                                or pending.get("phase") not in {"pausing", "draining", "stopping", "prepare", "starting", "failed"}):
        raise ValueError("The saved project switch needs recovery.")
    for runtime in (saved["active"], pending["runtime"] if pending else None):
        if runtime is None:
            continue
        if (not isinstance(runtime, dict) or not isinstance(runtime.get("project"), str)
                or not launcher.SLUG.fullmatch(runtime["project"]) or runtime.get("owner") not in {"symphony", "external"}
                or not isinstance(runtime.get("lease"), str) or not re.fullmatch(r"[a-f0-9]{32}", runtime["lease"])
                or type(runtime.get("port")) is not int
                or not all(isinstance(runtime.get(key), str) for key in ("name", "board", "read", "write", "connection_id", "profile_file"))):
            raise ValueError("The saved project runtime needs recovery.")
    return saved


def reserve(stack, locks, root, resources):
    launcher.acquire_lock(stack, locks, "project-manager")
    record = load_manager_record(root)
    pending = record["pending"]
    runtimes = [record["active"]]
    if pending and pending["phase"] in {"starting", "failed"}:
        runtimes.append(pending["runtime"])
    managed = {"profile-" + runtime["project"] for runtime in runtimes if runtime and not runtime.get("released")}
    # Older launchers do not hold the interlock but still lock their profile.
    for path in sorted(resources.glob("profile-*")):
        if path.name in managed:
            continue  # The supervisor must reconcile this possible orphan.
        with ExitStack() as probe:
            try:
                launcher.acquire_lock(probe, resources, path.name)
            except ValueError as error:
                raise ManagerError("A directly launched Symphony profile is still running. Stop it before opening Projects.") from error


class ProjectManager:
    def __init__(self, root, *, store=None, source=launcher.SYMPHONY, env=None, external_adapter=None):
        self.root = root
        self.source = source
        self.env = dict(os.environ if env is None else env)
        for inherited in ("LINEAR_API_KEY", "SYMPHONY_OPERATOR_READ_TOKEN", "SYMPHONY_OPERATOR_WRITE_TOKEN"):
            self.env.pop(inherited, None)
        self.locks = launcher.launch_lock_root(self.env)
        self.resources = launcher.default_state_home() / "locks"
        self.env["SYMPHONY_STATE_HOME"] = str(self.locks.parent)
        self.adapter_script = external_adapter
        self.port = None
        self.lock = threading.Lock()
        self.stop = threading.Event()
        self.csrf = secrets.token_urlsafe(32)
        self.lifecycle_id = secrets.token_hex(16)
        self.manifest = root / "manager.json"
        self.authority = root / "authority.json"
        self.store = store if store is not None else ProfileStore(
            root, source=source, tracker_endpoint=self.env.get("SYMPHONY_TEST_LINEAR_ENDPOINT") or launcher.DEFAULT_ENDPOINT,
        )
        self.record = load_manager_record(root)
        self.children = {}
        self.latest = None
        self.telegram_health = None
        self.thread = None

    def started(self, port):
        self.port = port
        # A persisted launch intent is closed before any recovery observation.
        pending = self.record["pending"]
        active = self.record["active"]
        self.grant("recovering" if pending or active else "idle", active or (pending or {}).get("runtime"))
        if not (active or pending):
            self.check_unmanaged_external()
        self.thread = threading.Thread(target=self.supervise, daemon=True)
        self.thread.start()

    def close(self):
        self.stop.set()
        if self.thread:
            self.thread.join()
        with self.lock:
            active, pending = self.record["active"], self.record["pending"]
            if active or pending:
                self.grant("recovering", active or pending["runtime"])
            if pending:
                return
            if active and not active.get("released"):
                try:
                    self.require_identity(active)
                    self.command(active, "pause", "shutdown-" + self.lifecycle_id)
                    self.stop_verified(active)
                    deadline = time.monotonic() + 5
                    while not self.slot_free(active) and time.monotonic() < deadline:
                        time.sleep(0.10)
                    if not self.slot_free(active):
                        return
                except (ValueError, OSError):
                    # Keep unfinished or unconfirmed work bound to its owner.
                    return
            if active:
                self.update(active=None)
            self.grant("inactive")

    @property
    def origin(self):
        return f"http://127.0.0.1:{self.port}"

    def grant(self, phase, runtime=None):
        record = {"phase": phase}
        if runtime:
            record.update({key: runtime[key] for key in ("project", "owner", "lease")})
        launcher.replace_private_record(self.authority, record)

    def update(self, **changes):
        self.write_record(**changes, revision=self.record["revision"] + 1)

    def write_record(self, **changes):
        record = {**self.record, **changes}
        launcher.replace_private_record(self.manifest, record)
        self.record = record

    def remember_error(self, action, operation, code, outcome, *, phase=None, pending=None):
        code = code if code in DIAGNOSTICS else "manager_unavailable"
        diagnostic = {"operation_id": operation, "action": action, "code": code, "message": DIAGNOSTICS[code]}
        if phase is not None:
            diagnostic["phase"] = phase
        if pending is None and self.record.get("last_error") == diagnostic:
            return
        LOG.warning("manager_operation id=%s action=%s code=%s outcome=%s phase=%s", operation, action, code, outcome, phase or "-")
        if pending is None:
            self.write_record(last_error=diagnostic)
        else:
            self.update(last_error=diagnostic, pending=pending)

    def transition(self, **changes):
        pending = {**self.record["pending"], **changes}
        if pending != self.record["pending"]:
            self.update(pending=pending)
            LOG.info("project_handoff id=%s project=%s phase=%s", pending["id"], pending["project"], pending["phase"])

    def snapshot(self):
        # Read a committed snapshot without waiting for a provider or runner
        # acknowledgment in the mutation lock.
        record = self.record
        observed = self.latest
        pending = record["pending"]
        active = record["active"]
        return {
            "revision": record["revision"],
            "csrf": self.csrf,
            "last_error": record.get("last_error"),
            "profiles": self.store.list_profiles(),
            "connections": self.store.list_connections(),
            "telegram": self.telegram_status(record),
            "active": self.public_active(active, observed),
            "transition": ({key: pending[key] for key in ("id", "phase", "project", "owner", "message", "issue", "work_phase", "can_cancel")
                            if key in pending} if pending else None),
        }

    def telegram_status(self, record):
        selected = record.get("telegram")
        if not selected:
            return {
                "configured": False, "profile": None, "available": False, "staged": False,
                "message": ("Pair Telegram in a standalone dashboard, stop the dashboard, and enroll that pairing "
                            "with the shared receiver. Then open the manager and select the pairing."),
            }
        active = record["active"]
        staged = bool(active and not active.get("released") and active.get("telegram_file") != selected["path"])
        cached = self.telegram_health
        receiving = None
        if (cached and cached["source"] == selected["path"]
                and time.monotonic() - cached["checked"] < TELEGRAM_HEALTH_EXPIRY):
            receiving = cached["receiving"]
        message = {
            None: "Checking whether the shared Telegram receiver is online.",
            True: "The shared Telegram receiver is online.",
            False: "The shared Telegram receiver is unavailable.",
        }[receiving]
        if staged:
            message = "Shared pairing saved for the next activation. " + message
        return {
            "configured": True, "profile": selected["profile"], "available": receiving is True and not staged,
            "staged": staged, "message": message,
        }

    def refresh_telegram_health(self):
        selected = self.record.get("telegram")
        if not selected:
            self.telegram_health = None
            return
        source = selected["path"]
        cached = self.telegram_health
        if cached and cached["source"] == source and time.monotonic() - cached["checked"] < TELEGRAM_HEALTH_INTERVAL:
            return
        receiving = telegram_receiving(Path(source))
        self.telegram_health = {"source": source, "receiving": receiving, "checked": time.monotonic()}

    @staticmethod
    def public_active(runtime, observed):
        if not runtime:
            return None
        available = observed is not None and observed["lease"] == runtime["lease"]
        return {
            "project": runtime["project"],
            "name": runtime["name"],
            "owner": runtime["owner"],
            "dashboard": f"http://127.0.0.1:{runtime['port']}/" if available else None,
            "intake": observed["intake"] if available else "unavailable",
            "available": available,
            "run": observed["run"] if available else None,
        }

    def mutate(self, action, body):
        with self.lock:
            operation = secrets.token_hex(16) if action in {"activate", "cancel", "intake"} else None
            try:
                self.apply_action(action, body, operation)
            except (OSError, ValueError) as error:
                if operation is None:
                    raise
                if isinstance(error, ManagerError):
                    status, code, message = error.status, error.code, str(error)
                elif isinstance(error, ValueError):
                    code = "activation_validation_failed" if action == "activate" else "invalid_settings"
                    status, message = 400, str(error)
                else:
                    status, code, message = 503, "manager_unavailable", "The requested local settings could not be accessed."
                pending = self.record["pending"]
                try:
                    self.remember_error(action, operation, code, "rejected" if status < 500 else "unconfirmed",
                                        phase=pending["phase"] if pending else None)
                except (OSError, ValueError):
                    LOG.warning("manager_diagnostic id=%s storage_unavailable", operation)
                raise ManagerError(message, code, status, operation_id=operation) from error
            return self.snapshot()

    def apply_action(self, action, body, operation):
        if self.stop.is_set():
            raise ManagerError("The project manager is shutting down.")
        if type(body.get("revision")) is not int or body["revision"] != self.record["revision"]:
            raise ManagerError("Settings changed. Refresh and try again.", "stale_revision", 409)
        if action == "connections":
            self.store.add_connection(body.get("name"), body.get("key"))
            self.update()
        elif action == "rename-connection":
            self.store.rename_connection(body.get("connection_id"), body.get("name"), body.get("previous_name"))
            self.update()
        elif action == "save":
            repair = body.get("repair_ignore", False)
            if not isinstance(repair, bool) or not isinstance(body.get("profile"), dict):
                raise ValueError("Provide a checked project and confirm any proposed ignore changes.")
            self.store.save(body["profile"], repair_ignore=repair)
            self.update()
        elif action == "telegram":
            self.select_telegram(body.get("profile"))
        elif action == "activate":
            self.activate(body.get("project"), operation)
        elif action == "cancel":
            self.cancel(body.get("id"))
        elif action == "intake":
            self.change_intake(body.get("project"), body.get("action"), operation)
        else:
            raise ManagerError("Unknown manager action.", "unknown_action", 404)

    def select_telegram(self, project):
        if self.record["pending"]:
            raise ManagerError("Finish the project switch before changing the shared Telegram pairing.", "switch_in_progress", 409)
        profile = self.store.get_profile(project)
        candidate = self.state_home() / "projects" / profile["id"] / ".symphony/telegram.json"
        if enrolled_receiver(candidate) is None:
            raise ValueError("The selected project needs an enrolled shared Telegram pairing.")
        self.update(telegram={"profile": profile["id"], "path": str(candidate)})

    def state_home(self):
        return self.locks.parent

    def external_path(self, name):
        if self.env.get("SYMPHONY_TEST_LINEAR_ENDPOINT"):
            endpoint = self.env.get("SYMPHONY_TEST_CONTROL_SOCKET")
            control = self.env.get("SYMPHONY_TEST_EXTERNAL_CONTROL_HOME")
            home = launcher.physical_path(control, "fixture External controller control home") if control else self.state_home() / "external-control"
            path = launcher.physical_path(endpoint, "fixture External controller socket") if endpoint else home / "control.sock"
            if not home.is_relative_to(self.state_home()) or path.parent != home:
                raise ValueError("Use the isolated External controller control directory for the fixture socket.")
            return path if name == "control.sock" else home / name
        return launcher.default_state_home() / "external-controller" / name

    def external_status(self, project):
        return private_socket_json(self.external_path("control.sock"), {"v": 1, "project": project, "action": "status"})

    def check_unmanaged_external(self):
        routes = launcher.read_private_record(self.external_path("routes.json"))
        if not routes or not routes.get("selected"):
            return
        selected = routes["selected"]
        if routes.get("owners", {}).get(selected) != "external":
            return
        status = self.external_status(selected)
        if status.get("selected") is not True or status.get("readyToRelease") is not True or status.get("intake") != "paused":
            raise ManagerError("Pause the current External controller project, finish its work, and verify the manager adapter before activation.")

    def external_adapter(self, owner):
        script = self.adapter_script
        control = self.external_path("control.sock")
        if owner == "symphony" and not (control.exists() or self.external_path("routes.json").exists()):
            return None
        if script is None or not script.is_file():
            raise ManagerError(DIAGNOSTICS["external_adapter_missing"], "external_adapter_missing", 400)
        if not control.is_socket():
            raise ManagerError(DIAGNOSTICS["external_controller_unavailable"], "external_controller_unavailable", 400)
        if self.env.get("SYMPHONY_TEST_LINEAR_ENDPOINT"):
            if not all(self.env.get(name) for name in ("SYMPHONY_TEST_EXTERNAL_PROJECT_ROOT", "SYMPHONY_TEST_EXTERNAL_CONTROL_HOME")):
                raise ManagerError("Use an isolated External controller fixture checkout, project root and control home.")
            if not script.is_relative_to(self.state_home().parent):
                raise ManagerError("The fixture External controller checkout must be isolated from the standalone adapter.")
        return script, control

    def preflight_external(self, owner):
        adapter = self.external_adapter(owner)
        if adapter is None:
            return
        script, control = adapter
        code = "external_adapter_incompatible"
        try:
            result = subprocess.run([sys.executable, "-B", str(script), "manager-capabilities"],
                                    cwd=script.parent, env=self.env, capture_output=True, stdin=subprocess.DEVNULL, timeout=5)
            capabilities = (json.loads(result.stdout, object_pairs_hook=launcher.profile_object)
                            if result.returncode == 0 and len(result.stdout) <= REQ_MAX else None)
            if (capabilities != {"managed_profiles": 1} or type(capabilities["managed_profiles"]) is not int):
                raise ValueError()
        except (OSError, ValueError, RecursionError, subprocess.TimeoutExpired) as error:
            raise ManagerError(DIAGNOSTICS[code], code, 409) from error
        code = "external_controller_incompatible"
        try:
            capabilities = private_socket_json(control, {"v": 1, "action": "capabilities"})
            if (capabilities != {"ok": True, "managed_profiles": 1} or type(capabilities["managed_profiles"]) is not int):
                raise ValueError()
        except ValueError as error:
            raise ManagerError(DIAGNOSTICS[code], code, 409) from error
        return script

    def register(self, runtime):
        script = self.preflight_external(runtime["owner"])
        if script is None:
            return
        command = [sys.executable, "-B", str(script), "register", "--symphony", str(self.source), "--profile", runtime["profile_file"],
                   "--manager-authority", str(self.authority), "--manager-lease", runtime["lease"],
                   "--linear-key-file", str(self.store.key_path(runtime["connection_id"])), "--paused"]
        try:
            result = subprocess.run(command, cwd=script.parent, env=self.env, capture_output=True, stdin=subprocess.DEVNULL, timeout=15)
        except (OSError, subprocess.TimeoutExpired) as error:
            raise ManagerError("The selected owner could not confirm paused registration.") from error
        if result.returncode != 0:
            raise ManagerError("The selected owner could not confirm paused registration.")
        status = self.external_status(runtime["project"])
        if (status.get("project") != runtime["project"] or status.get("owner") != runtime["owner"]
                or status.get("selected") is not True or status.get("managed") is not True
                or status.get("lease") != runtime["lease"] or status.get("intake") != "paused"):
            raise ManagerError("The selected owner could not confirm paused registration.")

    def record_runtime(self, profile, profile_file):
        runtime = {
            "project": profile["id"], "name": profile["name"], "owner": profile["intake_owner"], "board": profile["linear_project"],
            "port": profile["port"], "connection_id": profile["connection_id"], "profile_file": str(profile_file),
            "lease": secrets.token_hex(16), "read": secrets.token_urlsafe(32), "write": secrets.token_urlsafe(32),
            "telegram_file": (self.record.get("telegram") or {}).get("path", ""),
        }
        return runtime

    def activate(self, project, operation):
        if self.record["pending"]:
            raise ManagerError("Finish or cancel the current switch before activating another project.", "switch_in_progress", 409)
        profile = self.store.get_profile(project)
        profile_file = self.store.profile_path(project)
        loaded, _, _ = launcher.load_profile(profile_file, None, self.env, self.source)
        validation = self.store.validate(profile)
        if (not validation.get("valid") or validation.get("slug") != profile["linear_project"]
                or validation.get("id") != profile["linear_id"]):
            raise ManagerError(DIAGNOSTICS["linear_project_unconfirmed"], "linear_project_unconfirmed", 400)
        launcher.runtime_command(self.source)
        if loaded["delivery_policy"]["completion"] == "merge":
            if not github_ready(loaded, self.env):
                raise ManagerError(DIAGNOSTICS["github_access_unconfirmed"], "github_access_unconfirmed", 400)
        old = self.record["active"]
        if not old:
            self.check_unmanaged_external()
        runtime = self.record_runtime(profile, profile_file)
        if old and not old.get("released") and self.slot_free(old):
            if project != old["project"]:
                raise ManagerError("Recover the last active project and check its work before switching.", "recovery_required", 409)
            self.preflight_external(old["owner"])
            self.relaunch(old, operation)
            return
        outgoing = old if old and not old.get("released") else None
        self.preflight_external(runtime["owner"])
        self.preflight_slot(runtime, outgoing)
        pending = {
            "id": operation, "project": project, "owner": profile["intake_owner"], "runtime": runtime,
            "phase": "pausing" if outgoing else "prepare", "message": "Preparing the checked project.",
            "can_cancel": False, "pause_id": secrets.token_hex(16),
        }
        self.grant("switching", outgoing)
        self.update(pending=pending)

    def relaunch(self, runtime, operation):
        pending = {
            "id": operation, "project": runtime["project"], "owner": runtime["owner"], "runtime": runtime,
            "phase": "starting", "message": "Recovering the last project with intake paused.", "can_cancel": False,
        }
        self.update(pending=pending)
        self.grant("starting", runtime)
        try:
            self.launch(runtime)
        except (ValueError, OSError):
            self.fail_handoff("destination_start_failed", can_cancel=self.slot_free(runtime))

    def change_intake(self, project, action, operation):
        runtime = self.record["active"]
        if self.record["pending"] or not runtime or runtime["project"] != project or action not in ("pause", "resume"):
            raise ManagerError("The selected project changed. Refresh intake before trying again.", "inactive_project", 409)
        grant = launcher.read_private_record(self.authority)
        if grant != {key: runtime[key] for key in ("project", "owner", "lease")} | {"phase": "active"}:
            raise ManagerError("The active owner is being verified. Try again after confirmation.")
        current = self.observe(runtime)
        if self.latest is None or current["intake"] != self.latest["intake"]:
            self.latest = current
            self.update()
            raise ManagerError("Intake changed. Refresh and try again.", "stale_revision", 409)
        LOG.info("manager_intake id=%s project=%s action=%s", operation, project, action)
        self.command(runtime, action, operation)
        observed = self.observe(runtime)
        if observed["intake"] != ("paused" if action == "pause" else "enabled"):
            raise ManagerError("Intake was not confirmed. Refresh the confirmed state before retrying.")
        self.latest = observed
        self.update()
        LOG.info("manager_intake id=%s project=%s action=%s outcome=applied", operation, project, action)

    def cancel(self, operation):
        pending = self.record["pending"]
        old = self.record["active"]
        if not pending or pending["id"] != operation or not pending.get("can_cancel"):
            raise ManagerError("This switch is no longer safe to cancel.", "stale_switch", 409)
        restore = old and not old.get("released") and not self.slot_free(old)
        if restore:
            self.require_identity(old)
            observed = self.observe(old)
            if observed["intake"] != "paused":
                raise ManagerError("Wait for the current owner to confirm Pause before cancelling.")
            self.latest = observed
        else:
            self.latest = None
        self.update(pending=None)
        self.grant("active" if restore else "idle", old if restore else None)
        LOG.info("project_handoff id=%s phase=cancelled", operation)

    def native_status(self, runtime):
        code, value = local_json(runtime["port"], OPERATOR + "status", runtime["read"])
        if (code != 200 or value.get("profile_id") != runtime["project"]
                or (value.get("runtime") or {}).get("tracker_project") != runtime["board"]
                or not value.get("scope")):
            raise ManagerError("The dashboard has not confirmed the selected project and Linear board.")
        return value

    def bound_external(self, runtime):
        status = self.external_status(runtime["project"])
        if (status.get("project") != runtime["project"] or status.get("owner") != "external"
                or status.get("selected") is not True or status.get("managed") is not True
                or status.get("lease") != runtime["lease"] or type(status.get("revision")) is not int
                or status.get("intake") not in {"enabled", "paused"}):
            raise ManagerError("The external controller has not confirmed this project's activation lease.")
        return status

    def command(self, runtime, action, operation):
        if runtime["owner"] == "external":
            status = self.bound_external(runtime)
            reply = private_socket_json(self.external_path("control.sock"), {
                "v": 1, "project": runtime["project"], "action": action,
                # A retry at a different observed revision is a fresh pause
                # barrier for the same still-fenced handoff.
                "revision": status["revision"], "requestId": f"{operation}-{status['revision']}",
            })
            if reply.get("project") != runtime["project"] or reply.get("lease") != runtime["lease"]:
                raise ManagerError("The external controller did not acknowledge this project's intake action.")
            return
        status = self.native_status(runtime)
        payload = {
            "operation_id": operation, "scope": status["scope"],
            "action": "pause" if action == "pause" else "resume_intake", "target": {},
        }
        code, reply = local_json(runtime["port"], OPERATOR + "operations", runtime["write"], payload)
        if code not in (200, 202):
            raise ManagerError("Symphony did not accept the selected intake action.")
        deadline = time.monotonic() + 3
        while reply.get("status") == "pending" and time.monotonic() < deadline:
            time.sleep(0.08)
            code, reply = local_json(runtime["port"], OPERATOR + "operations/" + operation, runtime["read"])
            if code != 200:
                raise ManagerError("The Symphony intake action is not confirmed.")
        if reply.get("status") != "applied":
            raise ManagerError("The Symphony intake action is not confirmed.")

    def observe(self, runtime):
        value = self.native_status(runtime)  # Authenticates the exact child, including an External controller observer.
        if runtime["owner"] == "external":
            status = self.bound_external(runtime)
            live = status.get("run") or {}
            return {
                "lease": runtime["lease"], "intake": status.get("intake"),
                "ready": status.get("readyToRelease") is True,
                "run": ({"issue": live.get("issue"), "phase": live.get("phase"), "active": True}
                        if live.get("active") else None),
            }
        intake = value.get("intake") or {}
        if not intake.get("available"):
            raise ManagerError("This Symphony runner could not confirm its intake state.")
        held = value.get("holds") or []
        running = value.get("running") or []
        run = (running or held or [{}])[0]
        blocker = value.get("release_blocker") or {}
        issue = blocker.get("issue") or run.get("identifier") or next((item.get("identifier") for item in value.get("issues", [])
                                                if item.get("issue_id") == run.get("issue_id")), None)
        ready = value.get("ready_to_release") is True
        return {
            "lease": runtime["lease"], "intake": "paused" if intake.get("paused") else "enabled", "ready": ready,
            "run": ({"issue": issue, "phase": blocker.get("phase") or run.get("kind", "running"), "active": True}
                    if (run or blocker) and not ready else None),
        }

    def launch(self, runtime):
        env = dict(self.env)
        env.update(
            SYMPHONY_MANAGER_AUTHORITY=str(self.authority), SYMPHONY_MANAGER_LEASE=runtime["lease"],
            SYMPHONY_MANAGER_URL=self.origin, SYMPHONY_STATE_HOME=str(self.state_home()),
            SYMPHONY_MANAGER_TELEGRAM_FILE=runtime.get("telegram_file", ""),
            SYMPHONY_OPERATOR_READ_TOKEN=runtime["read"], SYMPHONY_OPERATOR_WRITE_TOKEN=runtime["write"],
            LINEAR_API_KEY=self.store.read_key(runtime["connection_id"]),
        )
        if self.env.get("SYMPHONY_TEST_LINEAR_ENDPOINT") and runtime["owner"] == "external":
            env["SYMPHONY_TEST_CONTROL_SOCKET"] = str(self.external_path("control.sock"))
        # Popen receives the key only for the launcher/tracker host. The
        # workflow snapshot's secret schema drops it from agent processes.
        argv = [sys.executable, "-B", str(self.source / "scripts/symphony_project.py"), "start", runtime["profile_file"]]
        self.children[runtime["lease"]] = subprocess.Popen(argv, cwd=self.source, env=env, start_new_session=True,
                                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def launch_record(self, runtime):
        return launcher.read_private_record(self.root / f"launch-{runtime['lease']}.json") or {}

    def slot_free(self, runtime):
        try:
            self.probe_slot(runtime)
        except (ValueError, OSError):
            return False
        return True

    def probe_slot(self, runtime, outgoing=None):
        same_profile = outgoing and runtime["project"] == outgoing["project"]
        same_port = outgoing and runtime["port"] == outgoing["port"]
        with ExitStack() as probe:
            if not same_profile:
                launcher.acquire_lock(probe, self.resources, "profile-" + runtime["project"])
            if not (same_profile and runtime["board"] == outgoing["board"]):
                launcher.acquire_lock(probe, self.resources, "linear-" + runtime["board"])
            if not same_port:
                launcher.acquire_lock(probe, self.resources, f"port-{runtime['port']}")
                launcher.check_port(runtime["port"])

    def preflight_slot(self, runtime, outgoing):
        if outgoing and (runtime["project"] == outgoing["project"] or runtime["port"] == outgoing["port"]):
            self.require_identity(outgoing)
            self.observe(outgoing)
        try:
            self.probe_slot(runtime, outgoing)
        except (ValueError, OSError) as error:
            raise ManagerError(DIAGNOSTICS["destination_in_use"], "destination_in_use", 409) from error

    def require_identity(self, runtime):
        record = self.launch_record(runtime)
        for kind in ("launcher", "runtime"):
            pid = record.get(kind)
            if live_process(pid, record.get(kind + "_identity")):
                return pid
        raise ManagerError("The runner's saved process identity is not confirmed.")

    def stop_verified(self, runtime):
        # Recheck the paused owner and exact child immediately before signaling.
        observed = self.observe(runtime)
        if not observed["ready"] or observed["intake"] != "paused":
            raise ManagerError("The outgoing project still needs to finish its current work.")
        os.kill(self.require_identity(runtime), signal.SIGTERM)

    def supervise(self):
        recover = True
        while not self.stop.wait(0.35):
            self.refresh_telegram_health()
            with self.lock:
                try:
                    if recover:
                        self.recover()
                        recover = False
                    self.advance()
                except (ManagerError, ValueError, OSError):
                    # A phase never advances on an ambiguous provider or
                    # process response. The operator can inspect this phase.
                    try:
                        self.note_unavailable()
                    except (ValueError, OSError):
                        LOG.warning("manager_state storage_unavailable")
                finally:
                    for lease, child in list(self.children.items()):
                        if child.poll() is not None:
                            del self.children[lease]

    def recover(self):
        pending = self.record["pending"]
        old = self.record["active"]
        if not old or old.get("released") or (pending and pending["phase"] in ("starting", "failed", "stopping", "prepare")):
            return
        if self.slot_free(old):
            self.latest = None
            return
        self.require_identity(old)
        self.command(old, "pause", "recover-" + self.lifecycle_id)
        self.latest = self.observe(old)
        if self.latest["intake"] != "paused":
            raise ManagerError("The recovered runner has not confirmed Pause.")
        self.grant("switching" if pending else "active", old)

    def fail_handoff(self, code, *, can_cancel):
        pending = self.record["pending"]
        self.grant("recovering", pending["runtime"])
        failed = {**pending, "phase": "failed", "message": DIAGNOSTICS[code], "can_cancel": can_cancel}
        self.remember_error("handoff", pending["id"], code, "failed", phase=pending["phase"], pending=failed)

    def note_unavailable(self):
        pending = self.record["pending"]
        if not pending:
            self.latest = None
        elif pending["phase"] in ("pausing", "draining", "stopping"):
            old = self.record["active"]
            can_cancel = pending["phase"] != "stopping" and old is not None and self.slot_free(old)
            self.latest = None
            message = "Waiting for the outgoing owner to confirm its state."
            if pending["message"] != message:
                self.remember_error("handoff", pending["id"], "outgoing_unconfirmed", "unconfirmed", phase=pending["phase"])
            self.transition(message=message, can_cancel=can_cancel)
        elif pending["phase"] == "starting":
            child = self.children.get(pending["runtime"]["lease"])
            if child and child.poll() is not None:
                self.fail_handoff("destination_start_failed", can_cancel=self.slot_free(pending["runtime"]))
            else:
                self.transition(message="Waiting for the destination to confirm paused readiness.")

    def advance(self):
        pending = self.record["pending"]
        old = self.record["active"]
        if not pending:
            if old and not old.get("released"):
                observed = self.observe(old)
                if self.latest is None or self.latest["intake"] != observed["intake"]:
                    self.update()
                self.latest = observed
            else:
                self.latest = None
            return
        phase = pending["phase"]
        if phase == "pausing":
            self.grant("switching", old)
            if old:
                self.command(old, "pause", pending["pause_id"])
                self.transition(phase="draining", message="Checking for current work before switching.", can_cancel=True)
            else:
                self.transition(phase="prepare", can_cancel=False)
        elif phase == "draining":
            self.latest = self.observe(old)
            if self.latest["ready"] and self.latest["intake"] == "paused":
                self.transition(phase="stopping", message="Releasing the outgoing dashboard.", can_cancel=False,
                                issue=None, work_phase=None)
                self.stop_verified(old)
            else:
                work = self.latest.get("run") or {}
                self.transition(message="Waiting for the current project to finish its work.",
                                issue=work.get("issue"), work_phase=work.get("phase"),
                                can_cancel=self.latest["intake"] == "paused")
        elif phase == "stopping":
            if not old or self.slot_free(old):
                self.latest = None
                self.update(active={**old, "released": True} if old else None,
                            pending={**pending, "phase": "prepare", "message": "Preparing the destination."})
                LOG.info("project_handoff id=%s project=%s phase=prepare", pending["id"], pending["project"])
            else:
                self.stop_verified(old)
        elif phase == "prepare":
            runtime = pending["runtime"]
            if not self.slot_free(runtime):
                self.fail_handoff("destination_in_use", can_cancel=True)
                return
            self.grant("starting", runtime)
            try:
                self.register(runtime)
            except (ValueError, OSError):
                self.fail_handoff("registration_unconfirmed", can_cancel=self.slot_free(runtime))
                return
            # Persist starting before Popen so recovery never replays a
            # possibly successful launch on a lost acknowledgement.
            self.transition(phase="starting", message="Starting the destination with intake paused.")
            try:
                self.launch(runtime)
            except (ValueError, OSError):
                self.fail_handoff("destination_start_failed", can_cancel=self.slot_free(runtime))
        elif phase == "starting":
            runtime = pending["runtime"]
            child = self.children.get(runtime["lease"])
            if child is None and self.slot_free(runtime):
                self.fail_handoff("destination_start_failed", can_cancel=True)
                return
            observed = self.observe(runtime)
            if observed["intake"] != "paused":
                raise ManagerError("The destination has not confirmed Pause.")
            self.require_identity(runtime)
            self.update(active=runtime, pending=None)
            self.grant("active", runtime)
            self.latest = observed
            LOG.info("project_handoff id=%s project=%s phase=complete", pending["id"], pending["project"])
        elif phase == "failed" and self.slot_free(pending["runtime"]):
            self.transition(can_cancel=True)


def github_ready(project, env):
    # Check identity and repository write access without publishing anything.
    try:
        host, name = repo_name(project["origin"])
        if host != "github.com":
            return False
        result = subprocess.run(
            ["gh", "api", "--hostname", host, "repos/" + name, "--jq", "{full_name, permissions}"],
            cwd=project["repository"], env={**env, "GH_PROMPT_DISABLED": "1"}, capture_output=True, timeout=10,
        )
        reply = json.loads(result.stdout) if result.returncode == 0 else {}
        identity = reply.get("full_name") if isinstance(reply, dict) else None
        permissions = reply.get("permissions") if isinstance(reply, dict) else None
        return (isinstance(identity, str) and identity.casefold() == name.casefold()
                and isinstance(permissions, dict) and permissions.get("push") is True)
    except (OSError, ValueError, LandingError, subprocess.TimeoutExpired):
        return False


class Handler(BaseHTTPRequestHandler):
    server_version = "SymphonyProjectManager"

    def log_message(self, _format, *_args):
        # Action telemetry is recorded by the manager with stable IDs.
        return

    @property
    def manager(self):
        return self.server.manager

    def send_body(self, code, value, mime):
        self.send_response(code)
        self.cors_headers()
        self.send_header("Content-Type", mime + "; charset=utf-8")
        self.send_header("Content-Length", str(len(value)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Content-Security-Policy", "default-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
        self.end_headers()
        self.wfile.write(value)

    def json_response(self, code, value):
        self.send_body(code, json.dumps(value, ensure_ascii=False).encode(), "application/json")

    def same_host(self):
        return self.headers.get_all("Host") == [f"127.0.0.1:{self.manager.port}"]

    def dashboard_url(self):
        record = self.manager.record
        active = self.manager.public_active(record["active"], self.manager.latest)
        return active["dashboard"] if active and active["available"] else None

    def allow_api(self, *, origin_required):
        if not self.same_host():
            return False
        origins = self.headers.get_all("Origin", [])
        if not origins and not origin_required:
            return True
        if origins == [self.manager.origin]:
            return True
        dashboard = self.dashboard_url()
        if dashboard and origins == [dashboard.rstrip("/")]:
            self.dashboard_origin = origins[0]
            return True
        return False

    def cors_headers(self):
        if origin := getattr(self, "dashboard_origin", None):
            self.send_header("Access-Control-Allow-Origin", origin)
            self.send_header("Vary", "Origin")

    def do_OPTIONS(self):
        path = urlsplit(self.path).path
        headers = {name.strip().lower() for name in self.headers.get("Access-Control-Request-Headers", "").split(",")}
        if (not path.startswith(PREFIX) or path.removeprefix(PREFIX) not in ACTIONS
                or self.headers.get("Access-Control-Request-Method") != "POST"
                or headers != {"content-type", "x-symphony-csrf"}
                or not self.allow_api(origin_required=True)):
            self.json_response(403, {"error": {"code": "foreign_origin", "message": "Open Symphony Settings."}})
            return
        self.send_response(204)
        self.cors_headers()
        self.send_header("Access-Control-Allow-Methods", "POST")
        self.send_header("Access-Control-Allow-Headers", "Content-Type, X-Symphony-CSRF")
        self.end_headers()

    def do_GET(self):
        url = urlsplit(self.path)
        path = url.path
        allowed = (self.allow_api(origin_required=False) if path == PREFIX + "state"
                   else self.same_host() and self.headers.get_all("Origin", []) in ([], [self.manager.origin]))
        if not allowed:
            self.json_response(403, {"error": {"code": "foreign_origin", "message": "Open the local manager address."}})
            return
        try:
            if path == PREFIX + "state":
                self.json_response(200, self.manager.snapshot())
                return
            if path in ("/", "/settings"):
                if not self.manager.record["pending"] and (dashboard := self.dashboard_url()):
                    tab = parse_qs(url.query).get("tab", ["projects"])[0]
                    tab = tab if tab in ("projects", "connections", "telegram", "runtime") else "projects"
                    self.send_response(303)
                    self.send_header("Location", dashboard + "settings?tab=" + tab)
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                name, mime = "manager.html", "text/html"
            elif path.startswith("/assets/manager/") and (name := path.removeprefix("/assets/manager/")) in ASSETS:
                mime = ASSETS[name]
            else:
                self.send_body(404, b"Page not found", "text/plain")
                return
            self.send_body(200, (self.manager.source / "dashboard-template" / name).read_bytes(), mime)
        except (OSError, ValueError):
            self.json_response(503, {"error": {"code": "manager_unavailable", "message": "Manager settings are unavailable."}})

    def do_POST(self):
        csrf = self.headers.get_all("X-Symphony-CSRF") or []
        if (not self.allow_api(origin_required=True)
                or len(csrf) != 1 or not secrets.compare_digest(csrf[0].encode(), self.manager.csrf.encode())):
            self.json_response(403, {"error": {"code": "foreign_origin", "message": "Reload the local manager page."}})
            return
        path = urlsplit(self.path).path
        if not path.startswith(PREFIX):
            self.json_response(404, {"error": {"code": "unknown_action", "message": "Unknown manager action."}})
            return
        action = path.removeprefix(PREFIX)
        if action not in ACTIONS:
            self.json_response(404, {"error": {"code": "unknown_action", "message": "Unknown manager action."}})
            return
        try:
            if self.headers.get_content_type() != "application/json" or self.headers.get("Transfer-Encoding"):
                raise ValueError()
            fields = self.headers.get_all("Content-Length") or []
            if len(fields) != 1 or not fields[0].isdigit() or not 1 <= (length := int(fields[0])) <= REQ_MAX:
                raise ValueError()
            self.connection.settimeout(4)
            body = json.loads(self.rfile.read(length), object_pairs_hook=launcher.profile_object)
            if not isinstance(body, dict):
                raise ValueError()
        except (OSError, ValueError, RecursionError):
            self.json_response(400, {"error": {"code": "invalid_request", "message": "Provide a JSON object."}})
            return
        try:
            if action in ("inspect", "validate"):
                with self.manager.lock:
                    if action == "inspect":
                        result = {"inspection": self.manager.store.inspect(body.get("repository"))}
                    else:
                        result = {"validation": self.manager.store.validate(body.get("profile"))}
            else:
                result = {"state": self.manager.mutate(action, body)}
            self.json_response(200, result)
        except ManagerError as error:
            details = {"code": error.code, "message": str(error)}
            if error.operation_id:
                details["operation_id"] = error.operation_id
            self.json_response(error.status, {"error": details})
        except ValueError as error:
            self.json_response(400, {"error": {"code": "invalid_settings", "message": str(error)}})
        except OSError:
            self.json_response(503, {"error": {"code": "manager_unavailable", "message": "The requested local settings could not be accessed."}})


def serve(port, env, external_adapter):
    locks = launcher.launch_lock_root(env)
    root = launcher.manager_directory(locks)
    with ExitStack() as stack:
        reserve(stack, locks, root, launcher.default_state_home() / "locks")
        launcher.private_dir(root)
        manager = ProjectManager(root, env=env, external_adapter=external_adapter)
        with ThreadingHTTPServer(("127.0.0.1", port), Handler) as server:
            server.manager = manager
            try:
                manager.started(server.server_port)
            except (OSError, ValueError):
                # Preserve any prior reservation. First enablement can release
                # its own idle reservation if verification failed.
                if not (manager.record["active"] or manager.record["pending"]):
                    manager.grant("inactive")
                raise
            print("Project manager is available at " + manager.origin, flush=True)
            try:
                server.serve_forever()
            finally:
                manager.close()


def shutdown(_signum, _frame):
    raise KeyboardInterrupt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("serve", "status"))
    parser.add_argument("--port", type=int, default=4200, help="Stable loopback manager port")
    parser.add_argument("--external-adapter", type=Path, help="Optional external controller adapter script")
    args = parser.parse_args()
    if not 1 <= args.port <= 65_535:
        parser.error("Use a loopback port from 1 to 65535")
    os.umask(0o077)
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    try:
        if args.command == "status":
            code, value = local_json(args.port, PREFIX + "state")
            if code != 200:
                raise ManagerError("The project manager is unavailable.")
            value.pop("csrf", None)
            print(json.dumps(value, ensure_ascii=False))
        else:
            signal.signal(signal.SIGTERM, shutdown)
            adapter = args.external_adapter.resolve() if args.external_adapter else None
            serve(args.port, dict(os.environ), adapter)
    except KeyboardInterrupt:
        pass
    except (OSError, ValueError) as error:
        print(f"Project manager: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
