"""Capture the exact source of an automatic verification in a private Git checkout."""

from contextlib import contextmanager, nullcontext
import hashlib
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time
import unicodedata


class SourceUnavailable(Exception):
    """The source could not be captured safely."""


class SourceChanged(SourceUnavailable):
    """The source differed from the authorized or captured bytes."""


_DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
_FINGERPRINT_VERSION = b"symphony-automatic-source-v1\0"
_DELETED = ("deleted", 0, hashlib.sha256(b"").digest(), 0)
_MAX_ENTRIES = 50_000
_MAX_GIT_OUTPUT = 32 * 1024 * 1024
_MAX_SOURCE_BYTES = 512 * 1024 * 1024
_SCAN_SECONDS = 30


def _time_left(deadline):
    remaining = _SCAN_SECONDS if deadline is None else deadline - time.monotonic()
    if remaining <= 0:
        raise SourceUnavailable("The source scan timed out.")
    return remaining


def _git(workspace, *args, isolated=False, input=None, stdin=None, stdout=subprocess.PIPE, deadline=None):
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    path = [part for part in env.get("PATH", os.defpath).split(os.pathsep) if os.path.isabs(part)]
    env["PATH"] = os.pathsep.join(path) or os.defpath
    env.update(GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0", GIT_NO_REPLACE_OBJECTS="1", GIT_NO_LAZY_FETCH="1")
    if isolated:
        env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    else:
        for key in ("GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_GLOBAL"):
            if key in os.environ:
                env[key] = os.environ[key]

    capture = stdout == subprocess.PIPE
    with (tempfile.TemporaryFile() if capture else nullcontext(stdout)) as output:
        subprocess.run(
            ["git", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-C", str(workspace), *args],
            env=env, input=input, stdin=stdin, stdout=output, stderr=subprocess.DEVNULL,
            check=True, timeout=_time_left(deadline),
        )
        if capture:
            output.seek(0)
            data = output.read(_MAX_GIT_OUTPUT + 1)
            if len(data) > _MAX_GIT_OUTPUT:
                raise SourceUnavailable("The Git source list exceeds the verification limit.")
            return data


def _paths(raw):
    if not raw:
        return []
    if raw[-1:] != b"\0":
        raise SourceUnavailable("Invalid Git path list.")
    if raw.count(b"\0") > _MAX_ENTRIES:
        raise SourceUnavailable("Too many source paths to verify.")
    return raw[:-1].split(b"\0")


def _safe_path(raw):
    path = raw.decode("utf-8")
    parts = path.split("/")
    if any(part.lower() in ("", ".", "..", ".git") for part in parts) or "\\" in path:
        raise SourceUnavailable("Unsafe source path.")
    if any(ord(char) < 32 or ord(char) == 127 for char in path):
        raise SourceUnavailable("Unsafe source path.")
    return parts


def _source_paths(names):
    paths = [(name, _safe_path(name)) for name in names]
    normalized = [tuple(unicodedata.normalize("NFC", part).casefold() for part in parts) for _, parts in paths]
    unique = set(normalized)
    if len(unique) != len(paths) or any(parts[:i] in unique for parts in unique for i in range(1, len(parts))):
        raise SourceUnavailable("Conflicting source paths.")
    return paths


def _index(workspace, isolated, deadline):
    root = _git(workspace, "rev-parse", "--show-toplevel", isolated=isolated, deadline=deadline)
    if root != os.fsencode(workspace) + b"\n":
        raise SourceUnavailable("The source is not a complete Git checkout.")
    head = _git(workspace, "rev-parse", "HEAD", isolated=isolated, deadline=deadline)
    if not re.fullmatch(rb"(?:[a-f0-9]{40}|[a-f0-9]{64})\n", head):
        raise SourceUnavailable("Invalid Git revision.")

    staged = _git(workspace, "ls-files", "--stage", "-z", isolated=isolated, deadline=deadline)
    tracked = set()
    objects = {head.strip()}
    for entry in _paths(staged):
        metadata, name = entry.split(b"\t", 1)
        mode, oid, stage = metadata.split(b" ")
        if mode not in (b"100644", b"100755", b"120000") or stage != b"0" or name in tracked:
            raise SourceUnavailable("Unsupported Git index entry.")
        if len(oid) != len(head) - 1 or not re.fullmatch(rb"[a-f0-9]+", oid):
            raise SourceUnavailable("Invalid Git object ID.")
        _safe_path(name)
        tracked.add(name)
        objects.add(oid)

    names = sorted(_paths(_git(
        workspace, "ls-files", "--cached", "--others", "--exclude-standard", "-z", isolated=isolated, deadline=deadline,
    )))
    if len(set(names)) != len(names) or not tracked.issubset(names):
        raise SourceUnavailable("Inconsistent Git source list.")
    return head, staged, objects, names


@contextmanager
def _directory(base, components):
    fd = os.dup(base)
    try:
        for part in components:
            child = os.open(part, _DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


def _identity(info):
    return info.st_dev, info.st_ino, info.st_mode, info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def _copy_regular(fd, name, original, destination, deadline):
    digest = hashlib.sha256()
    reader = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
    with os.fdopen(reader, "rb") as source:
        if _identity(original) != _identity(os.fstat(reader)):
            raise SourceChanged("A source file changed while being opened.")
        if destination is not None:
            destination.parent.mkdir(parents=True, exist_ok=True)
        with (destination.open("xb") if destination is not None else nullcontext()) as copy:
            remaining = original.st_size
            while remaining:
                _time_left(deadline)
                chunk = source.read(min(64 * 1024, remaining))
                if not chunk:
                    raise SourceChanged("A source file shrank while being read.")
                digest.update(chunk)
                remaining -= len(chunk)
                if copy is not None:
                    copy.write(chunk)
        if _identity(original) != _identity(os.fstat(reader)):
            raise SourceChanged("A source file changed while being read.")
    mode = stat.S_IMODE(original.st_mode)
    if destination is not None:
        destination.chmod(mode)
    return "regular", mode, digest.digest(), original.st_size


def _entry(root, parts, destination, deadline, bytes_left):
    _time_left(deadline)
    try:
        with _directory(root, parts[:-1]) as fd:
            name = parts[-1]
            info = os.stat(name, dir_fd=fd, follow_symlinks=False)
            if info.st_size > bytes_left:
                raise SourceUnavailable("The source exceeds the verification size limit.")
            if stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and not stat.S_IMODE(info.st_mode) & 0o7000:
                result = _copy_regular(fd, name, info, destination, deadline)
            elif stat.S_ISLNK(info.st_mode):
                target = os.readlink(name, dir_fd=fd)
                if Path(target).is_absolute():
                    raise SourceUnavailable("Absolute source symlink.")
                mode = stat.S_IMODE(info.st_mode)
                data = os.fsencode(target)
                if len(data) > bytes_left:
                    raise SourceUnavailable("The source exceeds the verification size limit.")
                if destination is not None:
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    destination.symlink_to(target)
                    if stat.S_IMODE(destination.lstat().st_mode) != mode:
                        os.chmod(destination, mode, follow_symlinks=False)
                result = "symlink", mode, hashlib.sha256(data).digest(), len(data)
            else:
                raise SourceUnavailable("Unsupported source entry.")
            if _identity(info) != _identity(os.stat(name, dir_fd=fd, follow_symlinks=False)):
                raise SourceChanged("A source entry changed during capture.")
            return result
    except FileNotFoundError:
        return _DELETED


def _private_git_controls(root, deadline):
    with _directory(root, [".git"]) as git_dir:
        for pointer in ("commondir", "objects/info/alternates", "objects/info/http-alternates"):
            if _entry(git_dir, pointer.split("/"), None, deadline, _MAX_GIT_OUTPUT) != _DELETED:
                raise SourceUnavailable("The private Git checkout references other Git metadata.")

        controls = [
            _entry(git_dir, name.split("/"), None, deadline, _MAX_GIT_OUTPUT)
            for name in ("HEAD", "index", "config", "info/exclude")
        ]
        head, index, config, excludes = controls
        if head[0] != "regular" or index[0] != "regular" or config[0] != "regular" or excludes[0] == "symlink":
            raise SourceUnavailable("Unsafe private Git checkout metadata.")
        return config, excludes


def _hash_field(digest, field):
    digest.update(len(field).to_bytes(8, "big"))
    digest.update(field)


def _manifest(workspace, destination=None, isolated=False, deadline=None):
    if deadline is None:
        deadline = time.monotonic() + _SCAN_SECONDS
    if workspace != workspace.resolve(strict=True):
        raise SourceUnavailable("The source path is no longer canonical.")
    root = os.open("/", _DIRECTORY)
    try:
        with _directory(root, workspace.parts[1:]) as fd:
            controls = _private_git_controls(fd, deadline) if isolated else None
            head, staged, objects, names = _index(workspace, isolated, deadline)
            digest = hashlib.sha256(_FINGERPRINT_VERSION)
            _hash_field(digest, head)
            _hash_field(digest, staged)
            digest.update(len(names).to_bytes(8, "big"))
            bytes_left = _MAX_SOURCE_BYTES
            entries = {}
            for name, parts in _source_paths(names):
                relative = Path(*parts)
                entry = _entry(fd, parts, destination / relative if destination is not None else None, deadline, bytes_left)
                kind, mode, content_hash, size = entry
                bytes_left -= size
                if kind == "symlink":
                    target = (workspace / relative).resolve()
                    if not target.is_relative_to(workspace) or ".git" in (part.lower() for part in target.relative_to(workspace).parts):
                        raise SourceUnavailable("A source symlink escapes the checkout.")
                _hash_field(digest, name)
                _hash_field(digest, kind.encode("ascii"))
                digest.update(mode.to_bytes(4, "big"))
                digest.update(size.to_bytes(8, "big"))
                digest.update(content_hash)
                entries[name] = entry
            if not os.path.samestat(os.fstat(fd), workspace.lstat()):
                raise SourceChanged("The source directory changed during capture.")
    finally:
        os.close(root)
    source = {"head": head, "staged": staged, "objects": objects, "entries": entries, "sha256": digest.hexdigest()}
    return source, controls


def fingerprint(workspace: Path) -> str:
    """Return the automatic verifier's versioned digest of the current source."""
    deadline = time.monotonic() + _SCAN_SECONDS
    try:
        source, _ = _manifest(workspace, deadline=deadline)
        if _manifest(workspace, deadline=deadline)[0] != source:
            raise SourceChanged("The source changed while fingerprinting.")
        return source["sha256"]
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
        raise SourceUnavailable("The source fingerprint is unavailable.") from None


def _install_git(workspace, checkout, source):
    object_format = "sha1" if len(source["head"].strip()) == 40 else "sha256"
    _git(checkout, "init", "--quiet", "--template=", f"--object-format={object_format}", isolated=True)
    with tempfile.TemporaryFile(dir=checkout.parent) as pack:
        objects = b"\n".join(sorted(source["objects"])) + b"\n"
        _git(workspace, "pack-objects", "--stdout", "--revs", input=objects, stdout=pack)
        pack.seek(0)
        _git(checkout, "index-pack", "--stdin", stdin=pack, isolated=True)
    head = source["head"].decode("ascii").strip()
    _git(checkout, "-c", "core.logAllRefUpdates=false", "update-ref", "--no-deref", "HEAD", head, isolated=True)
    _git(checkout, "update-index", "-z", "--index-info", input=source["staged"], isolated=True)


@contextmanager
def captured_checkout(workspace: Path, parent: Path, expected_sha256: str):
    """Yield the private checkout and its verified fingerprint, then check for drift."""
    try:
        parent = parent.resolve(strict=True)
        info = parent.lstat()
        if parent.is_relative_to(workspace) or info.st_uid != os.getuid() or not stat.S_ISDIR(info.st_mode) or info.st_mode & 0o077:
            raise SourceUnavailable("Unsafe verification parent directory.")
        if not re.fullmatch(r"[a-f0-9]{64}", expected_sha256):
            raise SourceUnavailable("Invalid source digest.")
        temporary = tempfile.TemporaryDirectory(prefix="source-", dir=parent)
    except (OSError, ValueError, RuntimeError, TypeError):
        raise SourceUnavailable("The verification directory is unavailable.") from None

    with temporary as directory:
        checkout = Path(directory).resolve()
        try:
            source, _ = _manifest(workspace, destination=checkout)
            if source["sha256"] != expected_sha256:
                raise SourceChanged("The worker checkout differs from the authorized source.")
            _install_git(workspace, checkout, source)
            snapshot, controls = _manifest(checkout, isolated=True)
            if snapshot != source or _manifest(workspace)[0] != source:
                raise SourceChanged("The source changed during capture.")
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
            raise SourceUnavailable("The source could not be captured safely.") from None

        try:
            yield checkout, snapshot["sha256"]
        finally:
            try:
                unchanged = _manifest(checkout, isolated=True) == (source, controls)
            except (SourceUnavailable, OSError, ValueError, RuntimeError, subprocess.SubprocessError):
                unchanged = False
            if not unchanged:
                raise SourceChanged("The checkout source changed during verification.")


def main(argv):
    if len(argv) != 3 or argv[1] != "--fingerprint":
        return 2
    try:
        digest = fingerprint(Path(argv[2]))
    except SourceUnavailable:
        return 1
    print(digest)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
