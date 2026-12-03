#!/usr/bin/env python3
"""Execute a host-owned verification plan and clean up its subprocess groups."""

from contextlib import contextmanager
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import select
import selectors
import signal
import stat
import subprocess
import sys
import tempfile
import time

OUTPUT_BYTES = 16_000


def private_directory(path, create=False):
    if path != path.resolve():
        raise ValueError("unsafe verification directory")
    if create:
        path.mkdir(mode=0o700, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError("unsafe verification directory")
    return path


def child_environment(state, home, tmp):
    path = [part for part in os.environ.get("PATH", os.defpath).split(os.pathsep) if os.path.isabs(part)]
    environment = {
        "HOME": str(home),
        "TMPDIR": tmp,
        "LANG": "en_US.UTF-8",
        "CI": "true",
        "DOTNET_CLI_HOME": str(home),
        "DOTNET_CLI_TELEMETRY_OPTOUT": "1",
        "DOTNET_NOLOGO": "1",
        "NUGET_PACKAGES": str(home / ".nuget" / "packages"),
        "PLAYWRIGHT_BROWSERS_PATH": str(home / ".cache" / "ms-playwright"),
        "XDG_CACHE_HOME": str(home / ".cache"),
        "npm_config_cache": str(home / ".npm"),
    }

    try:
        tools = private_directory(state / "host-tools")
        tool_bin = private_directory(tools / "bin")
    except (OSError, ValueError, RuntimeError):
        pass
    else:
        path.insert(0, str(tool_bin))
        try:
            dotnet = (tool_bin / "dotnet").resolve(strict=True)
            if dotnet.is_relative_to(tools) and dotnet.is_file():
                environment["DOTNET_ROOT"] = str(dotnet.parent)
        except (OSError, RuntimeError):
            pass
    environment["PATH"] = os.pathsep.join(path) or os.defpath
    return environment


def _process_table(pids=None, *, same_owner=True):
    selection = ["-A"] if pids is None else ["-p", ",".join(str(pid) for pid in pids)]
    result = subprocess.run(
        ["/bin/ps", *selection, "-o", "pid=,ppid=,pgid=,uid=,lstart=,stat="],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        env={"LC_ALL": "C", "TZ": "UTC"}, text=True, timeout=0.5,
    )
    if result.returncode and (pids is None or result.returncode != 1 or result.stdout.strip()):
        raise OSError("verification process observation failed")
    uid = str(os.getuid())
    processes = {}
    for line in result.stdout.splitlines():
        pid, parent, group, owner, start_and_state = line.split(maxsplit=4)
        started, state = start_and_state.rsplit(maxsplit=1)
        if (not same_owner or owner == uid) and not state.startswith("Z"):
            processes[int(pid)] = (int(parent), int(group), started.strip())
    return processes


def _step_members(child, observed):
    processes = _process_table()
    descendants = {}
    attached = {child.pid}
    for pid, (parent, group, started) in processes.items():
        descendants.setdefault(parent, []).append(pid)
        if group == child.pid or observed.get(pid) == started:
            attached.add(pid)

    pending = list(attached)
    while pending:
        for pid in descendants.get(pending.pop(), ()):
            if pid not in attached:
                attached.add(pid)
                pending.append(pid)

    members = {pid: processes[pid] for pid in attached if pid in processes}
    observed.clear()
    observed.update({pid: started for pid, (_, _, started) in members.items()})
    return members


def _signal_group(child, sig):
    # The step is a session leader. Its unreaped PID still owns this group ID.
    try:
        os.killpg(child.pid, sig)
    except ProcessLookupError:
        pass
    except PermissionError:
        # BSD may return EPERM when the only member is the unreaped leader.
        if _live_group_members(child, _process_table(same_owner=False)):
            raise


def _live_group_members(child, members):
    return any(group == child.pid for _, group, _ in members.values())


def _signal_detached(child, members, sig, signalled):
    targets = {}
    for pid, member in members.items():
        _, group, started = member
        if group != child.pid and (pid, started) not in signalled:
            targets[pid] = member
    if not targets:
        return
    for pid, member in _process_table(targets).items():
        if targets.get(pid) != member:
            continue
        try:
            os.kill(pid, sig)
        except ProcessLookupError:
            continue
        _, _, started = member
        signalled.add((pid, started))


def terminate_group(child, observed):
    signalled = set()
    failed = True
    try:
        members = _step_members(child, observed)
        if _live_group_members(child, members):
            _signal_group(child, signal.SIGTERM)
        grace = time.monotonic() + 3
        while members:
            _signal_detached(child, members, signal.SIGTERM, signalled)
            if time.monotonic() >= grace:
                break
            time.sleep(0.05)
            members = _step_members(child, observed)

        if members:
            deadline = time.monotonic() + 1
            forced = set()
            while members:
                _signal_detached(child, members, signal.SIGKILL, forced)
                if _live_group_members(child, members):
                    _signal_group(child, signal.SIGKILL)
                if time.monotonic() >= deadline:
                    raise OSError("owned verification processes did not stop")
                time.sleep(0.05)
                members = _step_members(child, observed)
        failed = False
    finally:
        try:
            if failed:
                _signal_group(child, signal.SIGKILL)
        finally:
            child.wait(timeout=1)


def outcome(status, step=None, code=None, output=b""):
    return {"status": status, "step": step, "code": code, "output": output.decode("utf-8", "replace")}


def _step_exited(child, wait_without_reaping):
    if wait_without_reaping is not None:
        return wait_without_reaping(os.P_PID, child.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT) is not None
    # Some macOS Python builds omit waitid. The step's PID is still reserved
    # until wait() reaps it, and the process table excludes zombies.
    return child.pid not in _process_table([child.pid], same_owner=False)


def execute(argv, cwd, env, deadline, include_output, cancelled):
    if cancelled() or select.select([sys.stdin], [], [], 0)[0]:
        return outcome("interrupted", code=125)
    if time.monotonic() >= deadline:
        return outcome("timed_out", code=124)
    try:
        child = subprocess.Popen(
            argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, start_new_session=True,
        )
    except FileNotFoundError:
        return outcome("executable_unavailable", code=127)
    except OSError:
        return outcome("executable_unavailable", code=126)

    output = b""
    observed = {}
    finished = False
    wait_without_reaping = getattr(os, "waitid", None)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(sys.stdin, selectors.EVENT_READ, "owner")
            selector.register(child.stdout, selectors.EVENT_READ, "child")
            next_observation = 0
            while not cancelled() and time.monotonic() < deadline:
                now = time.monotonic()
                sampled = now >= next_observation
                if sampled:
                    _step_members(child, observed)
                    next_observation = time.monotonic() + 0.05
                wait = max(0, min(deadline, next_observation) - time.monotonic())
                stream_closed = False
                for key, _ in selector.select(wait):
                    if key.data == "owner":
                        return outcome("interrupted", code=125, output=output)
                    data = os.read(key.fd, 4_096)
                    if not data:
                        stream_closed = True
                        selector.unregister(child.stdout)
                    elif include_output:
                        output = (output + data)[-OUTPUT_BYTES:]
                if cancelled() or time.monotonic() >= deadline:
                    break
                if (wait_without_reaping or sampled or stream_closed) and _step_exited(child, wait_without_reaping):
                    finished = True
                    if include_output:
                        output = drain_output(child.stdout, output, deadline)
                    break
        if not finished:
            if cancelled():
                return outcome("interrupted", code=125, output=output)
            return outcome("timed_out", code=124, output=output)
    finally:
        try:
            terminate_group(child, observed)
        finally:
            child.stdout.close()
    return outcome("completed", code=child.returncode, output=output)



def drain_output(stdout, tail, deadline):
    os.set_blocking(stdout.fileno(), False)
    while time.monotonic() < deadline:
        try:
            data = os.read(stdout.fileno(), 4_096)
        except BlockingIOError:
            break
        if not data:
            break
        tail = (tail + data)[-OUTPUT_BYTES:]
    return tail

@contextmanager
def profile_lock(root):
    state = private_directory(private_directory(root) / ".symphony", create=True)
    location = private_directory(state / "host-verification", create=True)
    lock = os.open(location / "profile.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        info = os.fstat(lock)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1 or info.st_mode & 0o077:
            raise ValueError("unsafe verification lock")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            yield None
        else:
            yield state, location
    finally:
        os.close(lock)


def hold_lease(root):
    with profile_lock(root) as lease:
        print("held" if lease is not None else "busy", flush=True)
        sys.stdin.buffer.read(1)


def run(root, workspace, request, cancelled):
    if workspace != workspace.resolve(strict=True) or not workspace.is_dir():
        raise ValueError("unsafe verification workspace")
    with profile_lock(root) as lease:
        if lease is None:
            return outcome("busy", code=75)
        state, location = lease
        home = private_directory(location / "home", create=True)
        deadline = time.monotonic() + request["timeout_ms"] / 1000
        with tempfile.TemporaryDirectory(prefix="symphony-host-") as temporary:
            env = child_environment(state, home, temporary)
            expected = request.get("source_sha256")
            if expected is None:
                return execute_plan(workspace, request, env, deadline, cancelled)
            with tempfile.TemporaryDirectory(prefix="checkout-", dir=location) as checkout:
                capture_root = Path(checkout)
                # Stop formatters from inheriting host rules above the captured repository.
                (capture_root / ".editorconfig").write_text("root = true\n", encoding="utf-8")
                return execute_captured(workspace, capture_root, expected, request, env, deadline, cancelled)


def execute_plan(workspace, request, env, deadline, cancelled):
    for index, argv in enumerate(request["steps"]):
        result = execute(argv, workspace, env, deadline, request["include_output"], cancelled)
        if result["status"] != "completed" or result["code"] != 0:
            return dict(result, step=index)
    return result


def load_source_helper():
    path = Path(__file__).with_name("symphony_verify_source.py")
    if path != path.resolve(strict=True) or not path.is_file():
        raise ValueError("unsafe verification source helper")
    spec = importlib.util.spec_from_file_location("symphony_verify_source", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def execute_captured(workspace, capture_root, expected, request, env, deadline, cancelled):
    source = load_source_helper()
    try:
        with source.captured_checkout(workspace, capture_root, expected) as (captured, verified_sha256):
            result = execute_plan(captured, request, env, deadline, cancelled)
        return dict(result, source_sha256=verified_sha256)
    except source.SourceChanged:
        return outcome("source_changed", code=125)
    except source.SourceUnavailable:
        return outcome("source_unavailable", code=125)


def main():
    stopped = False

    def cancel(_signal, _frame):
        nonlocal stopped
        stopped = True

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, cancel)
    try:
        if len(sys.argv) == 3 and sys.argv[1] == "--lease":
            hold_lease(Path(sys.argv[2]))
            return
        result = run(Path(sys.argv[1]), Path(sys.argv[2]), json.loads(sys.argv[3]), lambda: stopped)
    except (OSError, subprocess.TimeoutExpired, RuntimeError, ValueError):
        result = outcome("supervisor_error", code=125)
    if not stopped:
        print(json.dumps(result), flush=True)


if __name__ == "__main__":
    main()
