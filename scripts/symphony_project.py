#!/usr/bin/env python3
"""Check or launch a project-local Symphony dashboard and Linear worker."""

from __future__ import annotations

import argparse
import http.client
from contextlib import ExitStack, contextmanager
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlencode, urlsplit

SYMPHONY = Path(__file__).resolve().parents[1]
DEFAULT_ENDPOINT = "https://api.linear.app/graphql"
MAX_LINEAR_KEY_BYTES = 4096
WORKFLOW_SETTINGS = ".ai/workflow.json"
MAX_SETTINGS_BYTES = 65_536
ACK = "--i-understand-that-this-will-be-running-without-the-usual-guardrails"
REQUIRED = {"id", "name", "repository_key", "repository", "origin", "base_branch", "port"}
OPTIONAL = {"linear_project", "intake_settings", "workflow", "guidance", "verification", "automatic_verification",
            "intake_owner", "delivery_policy", "poll_interval_seconds"}
SLUG = re.compile(r"[a-z0-9][a-z0-9-]{0,47}")
STANDARD_STATES = {"backlog": "Backlog", "todo": "Todo", "active": "In Progress", "review": "In Review", "done": "Done"}
LEGACY_POLICY = {"version": 1, "completion": "working-tree", "promote_backlog": False, "states": STANDARD_STATES}
RUNTIME_SECTION_END = "<!-- end:symphony-runtime -->"


def text_value(value, field):
    if not isinstance(value, str) or not value.strip() or value != value.strip() or any(ord(c) < 32 for c in value):
        raise ValueError(f"{field} must be a nonempty single-line string")
    return value


def profile_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate profile field: {key}")
        result[key] = value
    return result


def physical_path(value, field):
    path = Path(text_value(value, field)).expanduser()
    if not path.is_absolute() or path != path.resolve():
        raise ValueError(f"{field} must be an absolute physical path without symlinks or traversal")
    return path


def relative_path(value, field):
    value = text_value(value, field)
    path = Path(value)
    if path.is_absolute() or value.startswith("-") or value != path.as_posix() or ".." in path.parts or not path.parts:
        raise ValueError(f"{field} must be a relative path inside its repository")
    return path


def git(repo, *args, accepted=(0,)):
    result = subprocess.run(
        ["git", "--no-optional-locks", "-C", str(repo), *args],
        stdin=subprocess.DEVNULL, capture_output=True, check=False,
    )
    if result.returncode not in accepted:
        raise ValueError(f"Target Git check failed ({args[0]}). Check its origin, base branch and ignore rules")
    return result


def inspect_repository(profile):
    repo = Path(profile["repository"])
    paths = git(repo, "worktree", "list", "--porcelain", "-z").stdout.split(b"\0")
    if not paths or paths[0] != b"worktree " + os.fsencode(repo):
        raise ValueError("repository must be the main Git checkout")
    origin = git(repo, "remote", "get-url", "origin").stdout.decode().rstrip("\n")
    if origin != profile["origin"]:
        raise ValueError("Target origin differs from the project profile")
    base = profile["base_branch"]
    if base.startswith("-") or base.startswith("refs/") or base == "HEAD" or "@{" in base:
        raise ValueError("base_branch must be a branch name under origin")
    git(repo, "check-ref-format", "refs/heads/" + base)
    ref = f"refs/remotes/origin/{base}"
    git(repo, "rev-parse", "--verify", "--end-of-options", ref + "^{commit}")
    for relative in (".ai/work", ".ai/worktrees"):
        path = repo / relative
        if path != path.resolve():
            raise ValueError(f"Unsafe target directory: {relative}")
        probe = relative + "/symphony-check/file"
        git(repo, "check-ignore", "--no-index", "--quiet", "--", probe)
        match = git(repo, "check-ignore", "--no-index", "-v", "--", probe).stdout
        rule = match.split(b"\t", 1)[0].rsplit(b":", 1)[-1]
        if relative.endswith("worktrees") and rule != b"/.ai/worktrees/":
            raise ValueError("Git must ignore worktrees with /.ai/worktrees/")
        if git(repo, "ls-files", "-z", "--", relative).stdout:
            raise ValueError(f"The target tracks files in {relative}")
    if git(repo, "check-ignore", "--no-index", "--quiet", "--", WORKFLOW_SETTINGS, accepted=(0, 1)).returncode != 1:
        raise ValueError(f"{WORKFLOW_SETTINGS} must stay visible to Git")
    for document in profile["guidance"]:
        path = repo / document
        if path != path.resolve():
            raise ValueError(f"Product guidance cannot cross a symlink: {document}")
        # Guidance belongs to the commit that supplies new issue worktrees.
        entry = git(repo, "ls-tree", "-z", ref, "--", ":(literal)" + document).stdout
        if not entry.startswith((b"100644 blob ", b"100755 blob ")):
            raise ValueError(f"Product guidance must be a file on origin/{base}: {document}")
    return git(repo, "rev-parse", "--path-format=absolute", "--git-common-dir").stdout.decode().rstrip("\n")


def parse_workflow(prompt):
    lines = prompt.splitlines(keepends=True)
    if not prompt.strip():
        raise ValueError("Shared workflow must include a Markdown prompt")
    if prompt.lstrip().splitlines()[0].strip() != "---":
        return prompt, None, None
    try:
        end = [line.rstrip("\r\n") for line in lines].index("---", 1)
        header = json.loads("".join(lines[1:end]), object_pairs_hook=profile_object)
        if not isinstance(header, dict) or set(header) not in ({"workflow_reporting"}, {"workflow_reporting", "delivery_policy"}):
            raise ValueError("expected workflow_reporting and optional delivery_policy")
        reporting = validate_reporting(header["workflow_reporting"])
        policy = validate_delivery_policy(header["delivery_policy"]) if "delivery_policy" in header else None
        prompt = "".join(lines[end + 1:])
        if not prompt.strip():
            raise ValueError("missing coordinator prompt")
        if policy and any(tag in prompt for tag in ("{{", "{%", RUNTIME_SECTION_END)):
            raise ValueError("versioned delivery instructions must be portable Markdown")
    except (TypeError, ValueError) as error:
        raise ValueError(f"Invalid shared workflow front matter: {error}") from error
    return prompt, reporting, policy


def load_workflow(path):
    prompt, reporting, _ = parse_workflow(path.read_text(encoding="utf-8"))
    return prompt, reporting


def validate_delivery_policy(policy):
    if not isinstance(policy, dict) or set(policy) != set(LEGACY_POLICY):
        raise ValueError("delivery_policy requires version, completion, promote_backlog and states")
    if type(policy["version"]) is not int or policy["version"] != 1:
        raise ValueError("unsupported delivery_policy version")
    if policy["completion"] not in ("working-tree", "merge") or type(policy["promote_backlog"]) is not bool:
        raise ValueError("delivery_policy needs a supported completion boundary and a boolean promote_backlog")
    states = policy["states"]
    if not isinstance(states, dict) or set(states) != set(STANDARD_STATES):
        raise ValueError("states requires backlog, todo, active, review and done")
    names = [text_value(name, "board state") for name in states.values()]
    if len({name.casefold() for name in names}) != len(names) or any(len(n.encode("utf-8")) > 96 for n in names):
        raise ValueError("board states must be distinct and fit within 96 bytes")
    return policy


def resolve_delivery(profile, definition):
    owner = profile.get("intake_owner", "symphony")
    if owner not in ("external", "symphony"):
        raise ValueError("intake_owner must be external or symphony")
    overrides = profile.get("delivery_policy", {})
    if not isinstance(overrides, dict) or not set(overrides) <= {"completion", "promote_backlog", "states"}:
        raise ValueError("profile delivery_policy can override completion, promote_backlog or states")
    if definition is None and (owner == "external" or overrides.keys() - {"promote_backlog"}):
        raise ValueError("select a versioned shared workflow for this intake owner or policy override")
    policy = validate_delivery_policy({**(definition or LEGACY_POLICY), **overrides})
    if policy["completion"] == "merge" and overrides.get("completion") != "merge":
        raise ValueError("verified merge requires an explicit project opt-in")
    if policy["completion"] == "merge" and not profile.get("automatic_verification"):
        raise ValueError("verified merge requires the project's automatic_verification checks")
    if policy["promote_backlog"] and overrides.get("promote_backlog") is not True:
        raise ValueError("Backlog promotion requires an explicit project opt-in")
    if owner == "symphony" and policy["states"] != STANDARD_STATES:
        raise ValueError("Symphony-owned local delivery requires its standard Linear state names")
    return owner, policy


class ProjectSettingsError(ValueError):
    """The dashboard can help the operator correct the product settings."""


def valid_board(board):
    return (isinstance(board, str) and SLUG.fullmatch(board)
            and not re.fullmatch(r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}", board))


def workflow_values(data, key, pinned_board):
    if (not isinstance(data, dict) or type(data.get("schemaVersion")) is not int or data["schemaVersion"] != 1
            or data.get("repositoryKey") != key):
        raise ProjectSettingsError(f"{WORKFLOW_SETTINGS} needs schemaVersion 1 and the registered repositoryKey.")
    linear = data.get("linear")
    board = linear.get("projectSlug") if isinstance(linear, dict) else None
    if not valid_board(board):
        raise ProjectSettingsError(f"{WORKFLOW_SETTINGS} needs the Linear project slug ID from the end of the project URL.")
    if pinned_board and pinned_board != board:
        raise ProjectSettingsError(f"{WORKFLOW_SETTINGS}: linear.projectSlug differs from the registered board {pinned_board}.")
    switch = data.get("symphony")
    if not isinstance(switch, dict) or set(switch) != {"promoteBacklog"} or type(switch["promoteBacklog"]) is not bool:
        raise ProjectSettingsError(f"{WORKFLOW_SETTINGS} needs a boolean symphony.promoteBacklog.")
    return board, switch["promoteBacklog"]


def read_settings_bytes(directory):
    fd = os.open("workflow.json", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size > MAX_SETTINGS_BYTES:
            raise ProjectSettingsError(f"{WORKFLOW_SETTINGS} must be a regular file of at most 64 KiB with one link.")
        contents = stream.read(MAX_SETTINGS_BYTES + 1)
        if len(contents) > MAX_SETTINGS_BYTES:
            raise ProjectSettingsError(f"{WORKFLOW_SETTINGS} exceeds 64 KiB.")
        return contents


def read_settings_object(contents):
    def invalid_constant(value):
        raise ValueError(f"{value} is not a JSON value")

    def finite_number(value):
        number = float(value)
        if not math.isfinite(number):
            invalid_constant(value)
        return number

    try:
        parsed = json.loads(contents.decode("utf-8"), object_pairs_hook=profile_object, parse_constant=invalid_constant,
                            parse_float=finite_number)
        # Python accepts escaped lone surrogates. Validate strings and keys before allowing either intake owner to use them.
        json.dumps(parsed, ensure_ascii=False).encode("utf-8")
        return parsed
    except (UnicodeError, ValueError, RecursionError) as error:
        raise ProjectSettingsError(f"{WORKFLOW_SETTINGS} must contain valid JSON with unique fields.") from error


@contextmanager
def settings_directory(repo, *, create=False):
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    with ExitStack() as stack:
        root = os.open(repo, flags)
        stack.callback(os.close, root)
        if create:
            try:
                os.mkdir(".ai", 0o755, dir_fd=root)
            except FileExistsError:
                pass
        directory = os.open(".ai", flags, dir_fd=root)
        stack.callback(os.close, directory)
        yield root, directory


def apply_intake_settings(profile, repo):
    try:
        with settings_directory(repo) as (_, directory):
            data = read_settings_object(read_settings_bytes(directory))
    except FileNotFoundError as error:
        raise ProjectSettingsError(f"Missing required project settings at {repo / WORKFLOW_SETTINGS}.") from error
    except OSError as error:
        raise ProjectSettingsError(f"Cannot read {repo / WORKFLOW_SETTINGS}. Use a regular file without symlinks.") from error
    board, enabled = workflow_values(data, profile["repository_key"], profile.get("linear_project"))
    overrides = profile.get("delivery_policy", {})
    if not isinstance(overrides, dict):
        raise ValueError("delivery_policy must be an object")
    profile["linear_project"] = board
    profile["delivery_policy"] = {**overrides, "promote_backlog": enabled}


def save_workflow_settings(project, revision, board, enabled):
    """The trusted local dashboard supplies the verified checkout and board pin."""
    workflow = {"schemaVersion": 1, "repositoryKey": project["repository_key"],
                "linear": {"projectSlug": board}, "symphony": {"promoteBacklog": enabled}}
    workflow_values(workflow, project["repository_key"], project.get("linear_project"))
    repo = physical_path(project["repository"], "repository")
    common = inspect_repository(project)
    with settings_directory(repo, create=True) as (root, directory):
        fcntl.flock(directory, fcntl.LOCK_EX)
        bind_state({**project, "linear_project": board}, common, project["tracker_endpoint"], create=False)

        def read_current():
            try:
                return read_settings_bytes(directory)
            except FileNotFoundError:
                return None

        def digest(contents):
            return "missing" if contents is None else hashlib.sha256(contents).hexdigest()

        current = read_current()
        if digest(current) != revision:
            raise ProjectSettingsError("Workflow settings changed. Review the current values before saving again.")
        if current is not None:
            try:
                previous = read_settings_object(current)
            except ProjectSettingsError:
                previous = None
            if isinstance(previous, dict):
                linear = previous.get("linear")
                if isinstance(linear, dict):
                    workflow["linear"] = {**linear, **workflow["linear"]}
                workflow = {**previous, **workflow}
        # Preserve valid extension fields even when indentation would exceed the file limit.
        encoded = (json.dumps(workflow, indent=2, ensure_ascii=False, allow_nan=False) + "\n").encode()
        if len(encoded) > MAX_SETTINGS_BYTES:
            encoded = json.dumps(workflow, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()
        if len(encoded) > MAX_SETTINGS_BYTES:
            raise ProjectSettingsError("The new settings exceed 64 KiB. Shorten the other fields before saving.")
        mode = (stat.S_IMODE(os.stat("workflow.json", dir_fd=directory, follow_symlinks=False).st_mode) & 0o777
                if current is not None else 0o644)
        temporary = ".workflow-" + secrets.token_hex(12)
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode, dir_fd=directory)
        try:
            with os.fdopen(fd, "wb") as stream:
                if current is not None:
                    os.fchmod(stream.fileno(), mode)
                stream.write(encoded)
                stream.flush()
                os.fsync(stream.fileno())
            if (not os.path.samestat(os.fstat(directory), os.stat(".ai", dir_fd=root, follow_symlinks=False))
                    or digest(read_current()) != revision):
                raise ProjectSettingsError("Workflow settings changed. Review the current values before saving again.")
            if revision == "missing":
                os.link(temporary, "workflow.json", src_dir_fd=directory, dst_dir_fd=directory)
            else:
                os.replace(temporary, "workflow.json", src_dir_fd=directory, dst_dir_fd=directory)
            os.fsync(directory)
        finally:
            try:
                os.unlink(temporary, dir_fd=directory)
            except FileNotFoundError:
                pass


def portable_instructions(prompt, reporting, policy, owner="external", intake_settings=None):
    roles = {r["id"]: r["label"] for r in reporting["roles"]}
    stages = [s["label"] + " — " + ", ".join(roles[r] for r in s["team"]) for s in reporting["stages"]]
    states = policy["states"]
    if policy["completion"] == "merge" and owner == "symphony":
        endpoint = (f"The Symphony host publishes the approved revision, confirms its PR merged into the registered "
                    f"base, moves the issue to {states['done']} and sends the completion message to the paired Telegram chat.")
    elif policy["completion"] == "merge":
        endpoint = ("The Workflow Coordinator publishes the verified issue branch, merges the reviewed PR into "
                    f"the registered base branch and confirms the remote merge before moving the issue to {states['done']}.")
    else:
        endpoint = "The assignment ends with verified local changes and a handoff in the registered worktree."
    if (intake_settings or policy["promote_backlog"]) and owner == "symphony":
        promotion = (f"When {states['todo']} is empty, the scheduler ranks eligible {states['backlog']} issues "
                     "by priority, creation time and identifier. It rechecks the choice before promotion.")
    elif intake_settings or policy["promote_backlog"]:
        promotion = (f"When intake is enabled and {states['todo']} has no eligible issue, the Product Manager "
                     f"and Staff Engineer can nominate one ready issue from {states['backlog']}. The Workflow "
                     f"Coordinator rechecks readiness before moving it to {states['todo']}.")
    else:
        promotion = f"When {states['todo']} has no eligible issue, wait for new work in that state."
    if intake_settings:
        promotion = (f"The following rule applies only while `symphony.promoteBacklog` in the primary checkout's "
                     f"`{intake_settings}` is true. " + promotion)
    instructions = (prompt.rstrip() + "\n\n## Stage order and responsibilities\n\n" +
                    "\n".join(f"{i}. {stage}" for i, stage in enumerate(stages, 1)) +
                    "\n\n## Project delivery settings\n\n" + endpoint + "\n\n" + promotion + "\n")
    if any(tag in instructions for tag in ("{{", "{%", RUNTIME_SECTION_END)):
        raise ValueError("Shared workflow labels and instructions must be portable Markdown")
    return instructions


def validate_reporting(value):
    def entries(items, fields):
        if not isinstance(items, list) or not 1 <= len(items) <= 32:
            raise ValueError("expected 1 to 32 stages or roles")
        seen = set()
        for item in items:
            if not isinstance(item, dict) or set(item) != fields:
                raise ValueError("stage or role has missing or unknown fields")
            if not isinstance(item["id"], str) or not SLUG.fullmatch(item["id"]) or item["id"] in seen:
                raise ValueError("stage and role IDs must be unique lowercase slugs")
            seen.add(item["id"])
            for field in fields - {"id", "team"}:
                if len(text_value(item[field], field).encode("utf-8")) > 256:
                    raise ValueError(f"{field} must fit within 256 bytes")
        return seen

    if not isinstance(value, dict) or set(value) != {"version", "stages", "roles"} or type(value["version"]) is not int or value["version"] != 1:
        raise ValueError("expected workflow_reporting version 1 with stages and roles")
    roles = entries(value["roles"], {"id", "label", "group", "color", "description", "output"})
    entries(value["stages"], {"id", "label", "team"})
    for stage in value["stages"]:
        team = stage["team"]
        if not isinstance(team, list) or not team or not all(isinstance(role, str) and role in roles for role in team) or len(set(team)) != len(team):
            raise ValueError("stage team must reference distinct declared roles")
    return value


def validate_automatic_verification(policy, reporting):
    if not isinstance(policy, dict) or set(policy) != {"stage", "steps"}:
        raise ValueError("automatic_verification requires exactly stage and steps")
    stage = text_value(policy["stage"], "automatic verification stage")
    if reporting is None or stage not in {item["id"] for item in reporting["stages"]}:
        raise ValueError("automatic verification stage must be declared in the shared workflow")
    steps = policy["steps"]
    if not isinstance(steps, list) or not 1 <= len(steps) <= 8:
        raise ValueError("automatic verification needs 1 to 8 steps")
    has_check = False
    for step in steps:
        if not isinstance(step, dict) or set(step) != {"label", "kind", "argv"}:
            raise ValueError("automatic verification step requires exactly label, kind and argv")
        if len(text_value(step["label"], "verification step label").encode("utf-8")) > 80:
            raise ValueError("verification step label must fit within 80 bytes")
        if step["kind"] not in ("prepare", "check"):
            raise ValueError("verification step kind must be prepare or check")
        has_check = has_check or step["kind"] == "check"
        argv = step["argv"]
        if not isinstance(argv, list) or not 1 <= len(argv) <= 16:
            raise ValueError("verification step argv requires 1 to 16 arguments")
        if any(len(text_value(arg, "verification step argument").encode("utf-8")) > 256 for arg in argv):
            raise ValueError("verification step arguments must fit within 256 bytes")
    if not has_check:
        raise ValueError("automatic verification requires a check step")


def load_profile(path, repository_override, env, source=SYMPHONY, *, intake_owner=None, completion=None, allow_setup=False, assigned_board=None):
    data = json.loads(Path(path).read_text(encoding="utf-8"), object_pairs_hook=profile_object)
    if not isinstance(data, dict) or not REQUIRED <= data.keys() or data.keys() - REQUIRED - OPTIONAL:
        raise ValueError("Profile has missing or unknown fields. See profiles/inventory.example.json")
    for key in REQUIRED - {"port"}:
        text_value(data[key], key)
    for key in ("id", "repository_key"):
        if not SLUG.fullmatch(data[key]):
            raise ValueError(f"{key} needs a lowercase slug, up to 48 characters")
    if type(data["port"]) is not int or not 1 <= data["port"] <= 65535:
        raise ValueError("port must be a TCP port between 1 and 65535")
    interval = data.get("poll_interval_seconds", 30)
    if type(interval) is not int or not 1 <= interval <= 3600:
        raise ValueError("poll_interval_seconds must be a whole number from 1 to 3600")
    origin = data["origin"]
    url = urlsplit(origin)
    if url.query or url.fragment or url.password or (url.scheme in {"http", "https"} and url.username):
        raise ValueError("Use an origin without credentials, query or fragment")
    if not (url.scheme in {"https", "ssh", "file"} or Path(origin).is_absolute() or re.fullmatch(r"git@[^: /]+:[^ ]+", origin)):
        raise ValueError("origin must be an HTTPS, SSH or local Git repository")
    repo = physical_path(repository_override or data["repository"], "repository")
    data["repository"] = str(repo)
    previous_settings = None
    if "intake_settings" in data:
        previous = relative_path(data["intake_settings"], "intake_settings")
        if previous.parent != Path(".ai") or previous.suffix != ".json":
            raise ValueError("The old intake_settings field must name a JSON file directly under .ai.")
        previous_settings = str(previous)
    data["intake_settings"] = WORKFLOW_SETTINGS
    if "linear_project" in data and not valid_board(data["linear_project"]):
        raise ValueError("linear_project must be the slug ID from the Linear project URL")
    guidance = data.get("guidance", [])
    if not isinstance(guidance, list):
        raise ValueError("guidance must be a list of product document paths")
    data["guidance"] = [str(relative_path(value, "guidance")) for value in guidance]
    verification = data.get("verification", [])
    if not isinstance(verification, list):
        raise ValueError("verification must be an array of command arguments")
    data["verification"] = [text_value(value, "verification argument") for value in verification]

    state_home = physical_path(env.get("SYMPHONY_STATE_HOME", str(default_state_home())), "SYMPHONY_STATE_HOME")
    state_root = state_home / "projects" / data["id"]
    if state_root.resolve() != state_root or state_root.is_relative_to(repo) or state_root.is_relative_to(source):
        raise ValueError("Profile state must be outside the code and Symphony checkouts, without symlinks")
    data["state_root"] = str(state_root)
    common_dir = inspect_repository(data)
    endpoint = env.get("SYMPHONY_TEST_LINEAR_ENDPOINT") or DEFAULT_ENDPOINT
    data["tracker_endpoint"] = endpoint
    identity = state_root / "identity.json"
    if identity.is_symlink():
        raise ValueError("Unsafe profile identity file")
    if identity.exists():
        saved = json.loads(identity.read_text(encoding="utf-8"))
        if not isinstance(saved, dict) or not valid_board(saved.get("linear_project")):
            raise ValueError("Invalid registered project identity. Check the private profile state.")
        saved_board = saved["linear_project"]
        data.setdefault("linear_project", saved_board)
        bind_state(data, common_dir, endpoint, create=False)
    data["registered_board"] = identity.is_file()
    data["board_needs_verification"] = not data.get("linear_project")
    if assigned_board is not None:
        if not valid_board(assigned_board) or data.get("linear_project", assigned_board) != assigned_board:
            raise ValueError("The assignment belongs to another Linear project.")
        data["linear_project"] = assigned_board
    try:
        apply_intake_settings(data, repo)
    except ProjectSettingsError as error:
        if not allow_setup:
            url = f"http://127.0.0.1:{data['port']}/settings?tab=workflow"
            raise ProjectSettingsError(f"{error} Open Workflow settings at {url} or run the configure command.") from error
        data["setup_required"] = True
        data.setdefault("linear_project", None)
        if not isinstance(data.get("delivery_policy", {}), dict):
            raise ValueError("delivery_policy must be an object")
        data["delivery_policy"] = {**data.get("delivery_policy", {}), "promote_backlog": False}
    workflow_dir = source / "workflows"
    workflow = workflow_dir / relative_path(data.get("workflow", "WORKFLOW.md"), "workflow")
    if workflow != workflow.resolve() or workflow.suffix != ".md" or not workflow.is_file():
        raise ValueError("Select a Markdown file inside Symphony's workflows directory")
    workflow_text = workflow.read_text(encoding="utf-8")
    prompt, reporting, definition = parse_workflow(workflow_text)
    source_prompt = prompt
    if intake_owner is not None:
        data["intake_owner"] = intake_owner
    if completion is not None:
        if not isinstance(data.get("delivery_policy", {}), dict):
            raise ValueError("delivery_policy must be an object")
        data["delivery_policy"] = {**data.get("delivery_policy", {}), "completion": completion}
    owner, policy = resolve_delivery(data, definition)
    data["intake_owner"] = owner
    data["delivery_policy"] = policy
    data["coordinator_enabled"] = definition is not None and owner == "symphony"
    data["shared_instructions"] = None
    coordinator_instructions = ""
    if definition is not None:
        data["shared_instructions"] = portable_instructions(prompt, reporting, policy, owner, data.get("intake_settings"))
        if data["coordinator_enabled"]:
            if policy["completion"] == "merge":
                required = {"qa": "qa", "review": "staff-engineer", "evaluate": "product-manager", "handoff": "coordinator"}
                teams = {stage["id"]: stage["team"] for stage in reporting["stages"]}
                checks = data["automatic_verification"]
                if (not isinstance(checks, dict) or checks.get("stage") != "qa"
                        or list(teams)[-4:] != list(required) or any(role not in teams.get(stage, []) for stage, role in required.items())):
                    raise ValueError("Native merge requires QA host checks and the QA, review, evaluate and handoff stages.")
            role = SYMPHONY / "workflows/roles/workflow-coordinator.md"
            coordinator_instructions = "\n" + role.read_text(encoding="utf-8")
            data["shared_instructions"] += coordinator_instructions
        adapter, _ = load_workflow(SYMPHONY / "workflows" / "WORKFLOW.md")
        native_prefix, marker, _ = adapter.partition(RUNTIME_SECTION_END)
        if not marker:
            raise ValueError("The shipping Symphony runtime prompt adapter is missing")
        prompt = native_prefix.rstrip() + "\n\n" + data["shared_instructions"]
    authority = {key: data.get(key) for key in (
        "id", "repository_key", "origin", "base_branch", "linear_project", "guidance",
        "verification", "automatic_verification", "intake_owner", "delivery_policy",
    )}
    def fingerprint(instructions, promotion):
        current = {**authority, "delivery_policy": {**policy, "promote_backlog": promotion}}
        encoded = json.dumps([workflow_text, instructions, current], sort_keys=True, separators=(",", ":"))
        return hashlib.sha256(encoded.encode()).hexdigest()

    # A settings filename or Backlog toggle change does not invalidate an assignment.
    historical_path = ".ai/loop.json"
    instructions = data["shared_instructions"]

    def with_settings_path(path):
        return instructions.replace(f"`{WORKFLOW_SETTINGS}` is true.", f"`{path}` is true.") if instructions else None

    data["workflow_digest"] = fingerprint(with_settings_path(historical_path), historical_path + "#symphony.promoteBacklog")
    compatible_digests = []
    compatible_prompts = []
    if instructions:
        old_paths = dict.fromkeys((historical_path, previous_settings or historical_path))
        for old_path in old_paths:
            old_instructions = with_settings_path(old_path)
            digest = fingerprint(old_instructions, old_path + "#symphony.promoteBacklog")
            if digest != data["workflow_digest"]:
                compatible_digests.append(digest)
            if data["coordinator_enabled"]:
                compatible_prompts.append((native_prefix.rstrip() + "\n\n" + old_instructions).strip())
        # The preceding version also let a profile supply the toggle directly. Only
        # accept those old fingerprints when the project and remaining policy still match.
        for promote in (False, True):
            previous = portable_instructions(source_prompt, reporting, {**policy, "promote_backlog": promote}, owner)
            previous += coordinator_instructions
            compatible_digests.append(fingerprint(previous, promote))
            if data["coordinator_enabled"]:
                compatible_prompts.append((native_prefix.rstrip() + "\n\n" + previous).strip())
    data["compatible_workflow_digests"] = compatible_digests
    data["compatible_workflow_prompts"] = compatible_prompts
    if reporting is not None:
        data["workflow_reporting"] = reporting
    if "automatic_verification" in data:
        validate_automatic_verification(data["automatic_verification"], reporting)
        helpers = ["symphony_verify.py", "symphony_verify_source.py"]
        if data["coordinator_enabled"] and policy["completion"] == "merge":
            helpers.extend(["symphony_publish.py", "symphony_reviews.py", "symphony_github.py"])
        for name in helpers:
            verifier = source / "scripts" / name
            if not verifier.is_file() or verifier != verifier.resolve():
                raise ValueError("The Symphony host verification helper is missing")
    helper = source / "scripts/symphony_workspace.py"
    if not helper.is_file() or helper != helper.resolve():
        raise ValueError("The Symphony worktree helper is missing")
    data.update(workflow=str(workflow), helper=str(helper), state_root=str(state_root))
    return data, prompt, common_dir


def load_assigned_profile(profile_path, source, slot, *, env=None):
    """Recover only the authority already pinned by an existing External controller assignment."""
    if (not isinstance(slot, dict) or slot.get("profile") != str(profile_path) or slot.get("symphony") != str(source)
            or not slot.get("runId") or not slot.get("issueUuid") or not slot.get("workflowDigest")
            or slot.get("phase") == "done" or (slot.get("phase") == "reviewed" and slot.get("policy", {}).get("completion") != "merge")):
        raise ValueError("The assignment does not match the selected project and host.")
    project, prompt, common = load_profile(profile_path, None, env or {}, source, allow_setup=True, assigned_board=slot.get("workflowBoard"))
    if (project["intake_owner"] != "external" or project["id"] != slot.get("projectId") or not project["linear_project"]
            or slot["workflowDigest"] not in (project["workflow_digest"], *project["compatible_workflow_digests"])):
        raise ValueError("The assignment does not match the registered project, board and workflow.")
    project["workflow_digest"] = slot["workflowDigest"]
    return project, prompt, common


def default_state_home():
    return Path.home() / ".local/state/software-factory"


def runtime_settings(project, env):
    endpoint = env.get("SYMPHONY_TEST_LINEAR_ENDPOINT")
    executable = env.get("SYMPHONY_TEST_CODEX")
    poll_interval = env.get("SYMPHONY_TEST_POLL_INTERVAL_MS")
    turn_timeout = env.get("SYMPHONY_TEST_TURN_TIMEOUT_MS")
    if endpoint:
        if not env.get("SYMPHONY_STATE_HOME"):
            raise ValueError("Set a separate SYMPHONY_STATE_HOME for loopback fixtures")
        url = urlsplit(endpoint)
        if (url.scheme != "http" or url.hostname not in {"127.0.0.1", "::1"}
                or not url.port or url.username or url.password or url.query or url.fragment):
            raise ValueError("SYMPHONY_TEST_LINEAR_ENDPOINT requires an HTTP loopback address and port")
    elif executable or poll_interval or turn_timeout:
        raise ValueError("A fixture Codex executable or polling rate requires a local fixture endpoint")
    if executable:
        path = physical_path(executable, "SYMPHONY_TEST_CODEX")
        if not path.is_file() or not os.access(path, os.X_OK):
            raise ValueError("SYMPHONY_TEST_CODEX must be an executable file")
    interval = int(poll_interval) if poll_interval else 1000 * project.get("poll_interval_seconds", 30)
    if not 1 <= interval <= 3600000:
        raise ValueError("Polling interval must be 1 to 3600000 milliseconds")
    timeout = int(turn_timeout) if turn_timeout else None
    if timeout is not None and not 1 <= timeout <= 3600000:
        raise ValueError("Fixture turn timeout must be 1 to 3600000 milliseconds")
    policy = project["delivery_policy"]
    states = policy["states"]
    # An explicitly mapped state takes precedence over the legacy terminal aliases.
    named_states = {name.casefold() for name in states.values()}
    terminal_names = ("Closed", states["done"], "Canceled", "Cancelled", "Duplicate")
    terminal_states = list(dict.fromkeys(name for name in terminal_names
                                         if name == states["done"] or name.casefold() not in named_states))
    return {
        "project": {key: value for key, value in project.items() if key not in ("workflow_reporting", "shared_instructions")},
        **({"workflow_reporting": project["workflow_reporting"]} if "workflow_reporting" in project else {}),
        "tracker": {
            "kind": "linear",
            "provider": {
                "endpoint": endpoint or DEFAULT_ENDPOINT, "api_key": "$LINEAR_API_KEY",
                "project_slug": project["linear_project"],
            },
            "active_states": [states[key] for key in ("todo", "active", "review")],
            "terminal_states": terminal_states,
        },
        "polling": {"interval_ms": interval},
        "workspace": {"root": project["state_root"]},
        "agent": {"max_concurrent_agents": 1, "max_turns": 1,
                  "backlog_review_enabled": project["intake_owner"] == "symphony" and policy["promote_backlog"]},
        "codex": {
            "command": shlex.join([executable or "codex", "app-server"]),
            "thread_sandbox": "workspace-write",
            **({"turn_timeout_ms": timeout} if timeout is not None else {}),
        },
        "server": {"host": "127.0.0.1", "port": project["port"]},
    }


def private_dir(path):
    if path.resolve() != path:
        raise ValueError("Profile state contains a symlink")
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.stat()
    if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) & 0o077:
        raise ValueError(f"Use an owner-only directory for profile state: {path}")


def acquire_lock(stack, directory, name, mode=fcntl.LOCK_EX):
    private_dir(directory)
    path = directory / name
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1 or info.st_mode & 0o077:
            raise ValueError("Unsafe Symphony session lock")
        try:
            fcntl.flock(fd, mode | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ValueError("Another Symphony session owns this profile, Linear project or port") from error
    except BaseException:
        os.close(fd)
        raise
    stack.callback(os.close, fd)
    return fd


def launch_lock_root(env):
    if endpoint := env.get("SYMPHONY_TEST_LINEAR_ENDPOINT"):
        address = urlsplit(endpoint)
        if (address.scheme != "http" or address.hostname not in {"127.0.0.1", "::1"} or not address.port
                or address.username or address.password or address.query or address.fragment
                or not env.get("SYMPHONY_STATE_HOME")):
            raise ValueError("Use a loopback tracker endpoint and separate state home for fixtures")
        state = physical_path(env["SYMPHONY_STATE_HOME"], "fixture state home")
        if state == default_state_home().resolve():
            raise ValueError("Use a separate state home for fixtures")
        return state / "locks"
    return default_state_home() / "locks"


def manager_directory(locks):
    return locks.parent / "manager"


def read_private_record(path):
    if path.resolve() != path:
        raise ValueError("Unsafe private Symphony state path")
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or info.st_nlink != 1 or info.st_mode & 0o077 or info.st_size > 1_048_576):
            raise ValueError("Unsafe private Symphony state file")
        contents = stream.read(1_048_577)
    if len(contents) > 1_048_576:
        raise ValueError("Private Symphony state is too large")
    record = json.loads(contents, object_pairs_hook=profile_object)
    if not isinstance(record, dict):
        raise ValueError("Invalid private Symphony state")
    return record


def replace_private_record(path, record):
    private_dir(path.parent)
    with tempfile.NamedTemporaryFile(mode="w", prefix=".state-", dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            json.dump(record, stream)
            stream.flush()
            os.fsync(stream.fileno())
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)
    directory = os.open(path.parent, os.O_DIRECTORY | os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def direct_launch_guard(stack, locks):
    fd = acquire_lock(stack, locks, "project-manager", fcntl.LOCK_SH)
    authority = read_private_record(manager_directory(locks) / "authority.json")
    if authority is not None and authority != {"phase": "inactive"}:
        raise ValueError("The project manager owns intake. Recover or stop it before starting directly.")
    return fd


def managed_launch_authority(project, env, locks):
    path = manager_directory(locks) / "authority.json"
    lease = env.get("SYMPHONY_MANAGER_LEASE", "")
    if env.get("SYMPHONY_MANAGER_AUTHORITY") != str(path) or not re.fullmatch(r"[a-f0-9]{32}", lease):
        raise ValueError("Invalid manager launch authority")
    authority = read_private_record(path)
    expected = {"phase": "starting", "project": project["id"], "owner": project["intake_owner"], "lease": lease}
    if authority != expected:
        raise ValueError("The manager did not authorize this project startup")
    return path.parent / f"launch-{lease}.json"


def process_identity(pid):
    if type(pid) is not int or pid <= 1:
        return ""
    result = subprocess.run(["ps", "-ww", "-p", str(pid), "-o", "lstart=", "-o", "command="],
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    return result.stdout.strip() if result.returncode == 0 else ""


def bind_state(project, common_dir, endpoint, *, create=True):
    state = Path(project["state_root"])
    if create:
        private_dir(state)
    path = state / "identity.json"
    identity = {key: project[key] for key in ("id", "linear_project", "repository", "repository_key", "origin")}
    identity.update(git_common_dir=common_dir, tracker_endpoint=endpoint)
    if path.is_symlink():
        raise ValueError("Unsafe profile identity file")
    if path.exists():
        if not path.is_file() or json.loads(path.read_text(encoding="utf-8")) != identity:
            raise ValueError("State already belongs to another project or target checkout")
        return
    if create:
        write_new_record(path, identity)


def write_new_record(path, contents):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False, encoding="utf-8") as record:
        name = Path(record.name)
        try:
            json.dump(contents, record)
            record.flush()
            os.fsync(record.fileno())
            os.link(name, path)
        finally:
            name.unlink(missing_ok=True)


def runtime_command(source):
    binary = source / "elixir/bin/symphony"
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise ValueError("Build elixir/bin/symphony first with mise exec -- mix build from elixir/")
    mise = shutil.which("mise")
    if not mise and (Path.home() / ".local/bin/mise").is_file():
        mise = str(Path.home() / ".local/bin/mise")
    if mise:
        return [mise, "exec", "--", str(binary)]
    if not shutil.which("escript"):
        raise ValueError("Start with the pinned mise toolchain available")
    return [str(binary)]


def run_child(argv, cwd, env, fds, activate=None, *, started=None):
    # The supervisor retains the locks; inherited copies also protect the child
    # during normal signal forwarding and shutdown.
    child = subprocess.Popen(argv, cwd=cwd, env=env, pass_fds=tuple(fds), start_new_session=True)
    stopping = False

    def forward(signum, _frame):
        nonlocal stopping
        stopping = True
        try:
            os.killpg(child.pid, signum)
        except ProcessLookupError:
            pass
    previous = {sig: signal.signal(sig, forward) for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)}
    try:
        if started:
            started(child.pid)
        while activate and not stopping and child.poll() is None:
            try:
                child.wait(timeout=1)
            except subprocess.TimeoutExpired:
                if not stopping and activate():
                    os.killpg(child.pid, signal.SIGTERM)
                    child.wait()
                    return 0 if not stopping else 128 + signal.SIGTERM
        result = child.wait()
        return result if result >= 0 else 128 - result
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
        if child.poll() is None:
            forward(signal.SIGTERM, None)
            child.wait()


def check_port(port):
    # Match a restarting HTTP server. Closed client connections in TIME_WAIT
    # must not look like another running dashboard on the same address.
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            probe.bind(("127.0.0.1", port))
        except OSError as error:
            raise ValueError("The dashboard port is in use. Stop the service using it before starting this profile") from error


def read_profile_linear_key(profile_id):
    if not isinstance(profile_id, str) or not SLUG.fullmatch(profile_id):
        raise ValueError("Invalid profile ID for the Linear key file")

    unavailable = "The profile Linear key must be a readable owner-only regular file with one link"
    directory_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    owner = os.getuid()

    def open_directory(stack, name, parent=None):
        fd = os.open(name, directory_flags, dir_fd=parent)
        stack.callback(os.close, fd)
        return fd

    def require_trusted_directory(fd):
        info = os.fstat(fd)
        if info.st_uid != owner or info.st_mode & 0o022:
            raise ValueError("The profile Linear key directories must be owner-owned and protect writes")

    try:
        home = Path.home()
        if not home.is_absolute() or ".." in home.parts:
            raise ValueError("Use an absolute home directory for the profile Linear key")
        with ExitStack() as stack:
            # Open every component so replacing a path with a symlink cannot redirect the read.
            directory = open_directory(stack, home.anchor)
            for component in home.parts[1:]:
                directory = open_directory(stack, component, directory)
            for component in (".config", "software-factory", profile_id):
                require_trusted_directory(directory)
                directory = open_directory(stack, component, directory)
            require_trusted_directory(directory)

            fd = os.open("linear-api-key", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
            stack.callback(os.close, fd)
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != owner or info.st_nlink != 1
                    or info.st_mode & 0o077 or info.st_size > MAX_LINEAR_KEY_BYTES):
                raise ValueError(unavailable)
            with os.fdopen(fd, "rb", closefd=False) as key_file:
                contents = key_file.read(MAX_LINEAR_KEY_BYTES + 1)
            if len(contents) > MAX_LINEAR_KEY_BYTES:
                raise ValueError(unavailable)
            return text_value(contents.decode("utf-8").strip(), "The profile Linear key")
    except FileNotFoundError:
        raise ValueError(f"Set LINEAR_API_KEY or add a private key at ~/.config/software-factory/{profile_id}/linear-api-key") from None
    except (OSError, RuntimeError, UnicodeError):
        raise ValueError(unavailable) from None


def ensure_native_intake_owner(project, routes):
    """An existing external registration must release its project before Symphony starts picking work."""
    try:
        info = routes.lstat()
    except FileNotFoundError:
        return
    if (routes != routes.resolve() or not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
            or info.st_mode & 0o077 or info.st_size > 65536):
        raise ValueError("Cannot verify the private project ownership registry.")
    registration = json.loads(routes.read_bytes())
    if not isinstance(registration, dict) or not isinstance(registration.get("owners"), dict):
        raise ValueError("Cannot verify registered intake owners.")
    owner = registration["owners"].get(project["id"])
    if owner not in (None, "symphony"):
        raise ValueError("The external controller owns intake for this project. Pause and drain it, then register the Symphony-owned profile before starting.")


def start(project, prompt, common_dir, settings, env, source=SYMPHONY, *, locked=None):
    is_fixture = settings["tracker"]["provider"]["endpoint"] != DEFAULT_ENDPOINT
    managed = bool(env.get("SYMPHONY_MANAGER_AUTHORITY") or env.get("SYMPHONY_MANAGER_LEASE"))
    child_env = dict(env)
    child_env["SYMPHONY_PROJECT_ID"] = project["id"]
    child_env["SYMPHONY_INTAKE_OWNER"] = project["intake_owner"]
    child_env.pop("SYMPHONY_CONTROL_SOCKET", None)
    if project["intake_owner"] == "external":
        control = default_state_home() / "external-controller/control.sock"
        if "SYMPHONY_TEST_CONTROL_SOCKET" in env:
            if not is_fixture:
                raise ValueError("A fixture control socket requires a local fixture endpoint")
            control = physical_path(env["SYMPHONY_TEST_CONTROL_SOCKET"], "SYMPHONY_TEST_CONTROL_SOCKET")
            if not control.is_relative_to(Path(project["state_root"]).parents[1]):
                raise ValueError("A fixture control socket must be under its isolated state home")
        child_env["SYMPHONY_CONTROL_SOCKET"] = str(control)
    if managed:
        child_env["LINEAR_API_KEY"] = text_value(child_env.get("LINEAR_API_KEY", ""), "Selected Linear connection key")
    elif is_fixture:
        child_env["LINEAR_API_KEY"] = "symphony-local-fixture"
    elif not child_env.get("LINEAR_API_KEY", "").strip():
        child_env["LINEAR_API_KEY"] = read_profile_linear_key(project["id"])
    command = runtime_command(source)
    state = Path(project["state_root"])
    with ExitStack() as stack:
        reservation = launch_lock_root(env)
        locks = default_state_home() / "locks"
        fds = list(locked) if locked is not None else []
        if locked is None:
            if not managed:
                fds.append(direct_launch_guard(stack, reservation))
            fds.extend(acquire_lock(stack, locks, name) for name in (
                "profile-" + project["id"], "linear-" + project["linear_project"], f"port-{project['port']}",
            ))
        check_port(project["port"])
        if project["intake_owner"] == "symphony" and not is_fixture:
            ensure_native_intake_owner(project, default_state_home() / "external-controller/routes.json")
        identity = managed_launch_authority(project, env, reservation) if managed else None
        bind_state(project, common_dir, settings["tracker"]["provider"]["endpoint"])
        if managed or project["intake_owner"] == "external":
            operator = state / ".symphony" / "operator-state.json"
            private_dir(operator.parent)
            if operator.is_symlink() or (operator.exists() and not operator.is_file()):
                raise ValueError("Unsafe native operator state")
            if not operator.exists():
                write_new_record(operator, {"paused": True, "holds": {}, "instructions": {}})
            elif managed:
                replace_private_record(operator, {**read_private_record(operator), "paused": True})
        if not identity:
            return launch_snapshot(stack, command, source, state, settings, prompt, child_env, fds)
        processes = {"launcher": os.getpid(), "launcher_identity": process_identity(os.getpid())}
        replace_private_record(identity, processes)

        def started(pid):
            replace_private_record(identity, {**processes, "runtime": pid, "runtime_identity": process_identity(pid)})

        return launch_snapshot(stack, command, source, state, settings, prompt, child_env, fds, started=started)


def launch_snapshot(stack, command, source, state, settings, prompt, child_env, fds, activate=None, *, started=None):
    contents = ("---\n" + json.dumps(settings, ensure_ascii=False) + "\n---\n" + prompt).encode()
    with tempfile.NamedTemporaryFile(prefix="run-", suffix=".md", dir=state, delete=False) as snapshot:
        snapshot.write(contents)
        snapshot.flush()
        os.fchmod(snapshot.fileno(), 0o400)
        path = Path(snapshot.name)
    stack.callback(path.unlink, missing_ok=True)
    child_env.update(SYMPHONY_PROJECT_SNAPSHOT=str(path), SYMPHONY_PROJECT_SNAPSHOT_SHA256=hashlib.sha256(contents).hexdigest())
    argv = [*command, ACK, "--project-profile", "--logs-root", str(state / "logs"), str(path)]
    if started:
        return run_child(argv, source / "elixir", child_env, fds, started=started)
    if activate is None:
        return run_child(argv, source / "elixir", child_env, fds)
    return run_child(argv, source / "elixir", child_env, fds, activate)


def verify_new_board(project, key):
    """Read the candidate project before a first registration can pin its board."""
    url = urlsplit(project["tracker_endpoint"])
    connection = (http.client.HTTPSConnection if url.scheme == "https" else http.client.HTTPConnection)(
        url.hostname, url.port, timeout=5)
    query = "query SymphonyWorkflowProject($projectSlug: String!) { project(id: $projectSlug) { slugId } }"
    try:
        body = json.dumps({"query": query, "variables": {"projectSlug": project["linear_project"]}})
        connection.request("POST", url.path, body, {"Content-Type": "application/json", "Authorization": key})
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError("Linear could not verify the project. Check tracker access and the project slug ID.")
        contents = response.read(16_385)
        if len(contents) > 16_384:
            raise ValueError("Linear returned an unexpected response. The board is still editable.")
        result = json.loads(contents)
        data = result.get("data") if isinstance(result, dict) and not result.get("errors") else None
        if not isinstance(data, dict) or data.get("project") != {"slugId": project["linear_project"]}:
            raise ValueError("Linear could not confirm this project. Check the slug ID and the API key's project access.")
    except (OSError, http.client.HTTPException, json.JSONDecodeError) as error:
        raise ValueError("Linear is unavailable. The board is still editable and Symphony will try again.") from error
    finally:
        connection.close()


def bind_configured_board(project, common_dir):
    """Pin the verified board while excluding settings saves from another tab."""
    with settings_directory(project["repository"]) as (_, directory):
        fcntl.flock(directory, fcntl.LOCK_EX)
        data = read_settings_object(read_settings_bytes(directory))
        workflow_values(data, project["repository_key"], project["linear_project"])
        bind_state(project, common_dir, project["tracker_endpoint"])


def start_setup(project, reload_profile, env, source=SYMPHONY):
    """Keep the same local address and profile locks while the operator completes setup."""
    state = Path(project["state_root"])
    if env.get("SYMPHONY_MANAGER_AUTHORITY") or env.get("SYMPHONY_MANAGER_LEASE"):
        raise ValueError("Complete the project settings in the manager before activation")
    reservation = launch_lock_root(env)
    locks = default_state_home() / "locks"
    ready = []
    with ExitStack() as stack:
        fds = [direct_launch_guard(stack, reservation), acquire_lock(stack, locks, "profile-" + project["id"]),
               acquire_lock(stack, locks, f"port-{project['port']}")]
        check_port(project["port"])
        private_dir(state)
        status_file = stack.enter_context(tempfile.NamedTemporaryFile(prefix="setup-", dir=state))
        project = {**project, "setup_required": True, "setup_status_file": status_file.name}
        if project["board_needs_verification"]:
            project["linear_project"] = None
        setup = {"project": project, "tracker": {"kind": "memory"}, "workspace": {"root": str(state)},
                 "server": {"host": "127.0.0.1", "port": project["port"]}}
        previous = None
        last_check = {}

        def report(message):
            nonlocal previous
            if previous != message:
                status_file.seek(0)
                status_file.write(message.encode("utf-8"))
                status_file.truncate()
                status_file.flush()
                previous = message

        def activate():
            if not (Path(project["repository"]) / WORKFLOW_SETTINGS).is_file():
                report("")
                return False
            try:
                configured, prompt, common = reload_profile()
                if any(configured[k] != project[k] for k in ("id", "repository_key", "repository", "origin", "base_branch", "port", "state_root", "intake_owner")):
                    raise ValueError("The host profile changed. Restart the launcher with the intended profile.")
                settings = runtime_settings(configured, env)
                key = "symphony-local-fixture"
                if configured["tracker_endpoint"] == DEFAULT_ENDPOINT:
                    key = env.get("LINEAR_API_KEY", "").strip() or read_profile_linear_key(configured["id"])
                    if configured["intake_owner"] == "symphony":
                        ensure_native_intake_owner(configured, default_state_home() / "external-controller/routes.json")
                if configured["board_needs_verification"]:
                    board = configured["linear_project"]
                    if last_check.get("verified") != board:
                        if last_check.get("board") == board and last_check.get("retry_after", 0) > time.monotonic():
                            return False
                        last_check.update(board=board, verified=None, retry_after=time.monotonic() + 15)
                        verify_new_board(configured, key)
                        last_check["verified"] = board
                with ExitStack() as lease:
                    fd = acquire_lock(lease, locks, "linear-" + configured["linear_project"])
                    if configured["board_needs_verification"]:
                        bind_configured_board(configured, common)
                    stack.enter_context(lease.pop_all())
            except ProjectSettingsError:
                report("")
                return False
            except (ValueError, OSError) as error:
                report(str(error))
                return False
            fds.append(fd)
            ready.append((configured, prompt, common, settings))
            return True

        print(f"Project setup. Open http://127.0.0.1:{project['port']}/settings?tab=workflow to configure {WORKFLOW_SETTINGS}.", flush=True)
        child_env = {k: v for k, v in env.items() if k not in ("LINEAR_API_KEY", "SYMPHONY_CONTROL_SOCKET")}
        result = launch_snapshot(stack, runtime_command(source), source, state, setup, "Configure the project workflow.", child_env, fds, activate)
        if result or not ready:
            return result
        return start(*ready[0], env, source, locked=fds)


def configure(project):
    """Attended alternative to the dashboard. Polling commands never read stdin."""
    if not sys.stdin.isatty():
        raise ValueError(f"Use an interactive terminal or open http://127.0.0.1:{project['port']}/settings?tab=workflow.")
    settings_path = Path(project["repository"]) / WORKFLOW_SETTINGS
    if settings_path.is_symlink() or settings_path != settings_path.resolve():
        raise ValueError(f"Unsafe {WORKFLOW_SETTINGS} path")
    if settings_path.exists() and (not settings_path.is_file() or settings_path.stat().st_size > MAX_SETTINGS_BYTES):
        raise ValueError(f"Check the type and size of {settings_path}.")
    revision = hashlib.sha256(settings_path.read_bytes()).hexdigest() if settings_path.exists() else "missing"
    pin = project.get("linear_project")
    board = input(f"Linear project slug ID [{pin}]: " if pin else "Linear project slug ID: ").strip() or pin
    answer = input("Promote eligible Backlog issues to Todo? [y/N] ").strip().lower()
    if answer not in ("", "n", "no", "y", "yes"):
        raise ValueError("Enter yes or no for Backlog promotion.")
    target = {**project, "linear_project": None} if project["board_needs_verification"] else project
    save_workflow_settings(target, revision, board, answer in ("y", "yes"))
    print(f"Saved {settings_path}")
    return 0


def coordinator_command(project, command, env):
    if not project.get("coordinator_enabled"):
        raise ValueError("Select a Symphony-owned profile using a versioned Software Factory workflow.")
    token_name = "SYMPHONY_OPERATOR_WRITE_TOKEN" if command == "pickup" else "SYMPHONY_OPERATOR_READ_TOKEN"
    token = env.get(token_name) or (env.get("SYMPHONY_OPERATOR_WRITE_TOKEN") if command == "next" else None)
    if not token:
        raise ValueError(f"Set {token_name} to the token configured on the running dashboard.")
    target = {"project": project["id"], "board": project["linear_project"], "workflow": project["workflow_digest"]}
    route = "/api/operator/v1/coordinator/next"
    headers = {"Authorization": "Bearer " + token, "Content-Type": "application/json"}
    # A direct loopback connection never follows a redirect carrying the operator credential.
    conn = http.client.HTTPConnection("127.0.0.1", project["port"], timeout=65)
    try:
        if command == "next":
            conn.request("GET", route + "?" + urlencode(target), headers=headers)
        else:
            conn.request("POST", route, json.dumps(target), headers)
        response = conn.getresponse()
        if response.status != 200:
            raise ValueError(f"Coordinator returned HTTP {response.status}. Check the running profile and operator API access.")
        result = json.loads(response.read(16384))
        if (not isinstance(result, dict) or result.get("project") != target["project"]
                or result.get("board") != target["board"] or not isinstance(result.get("status"), str)):
            raise ValueError("The running coordinator did not confirm the selected project.")
        return result
    finally:
        conn.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("check", "configure", "start", "next", "pickup"),
                        help="check the profile, start its timer, preview the next issue, or run one pickup pass")
    parser.add_argument("profile", type=Path)
    parser.add_argument("--repository", help="override the location of this project's main checkout")
    parser.add_argument("--every", type=int, metavar="SECONDS", help="check for work at this interval when starting Symphony")
    parser.add_argument("--intake-owner", choices=("symphony", "external"), help="select the owner for this launch")
    parser.add_argument("--completion", choices=("working-tree", "merge"), help="select the verified endpoint for this launch")
    args = parser.parse_args()
    try:
        def load(allow_setup=False):
            project, prompt, common = load_profile(args.profile, args.repository, os.environ,
                                                  intake_owner=args.intake_owner, completion=args.completion, allow_setup=allow_setup)
            if args.every is not None:
                if args.command != "start" or not 1 <= args.every <= 3600 or project["intake_owner"] != "symphony":
                    raise ValueError("--every requires a Symphony-owned start and 1 to 3600 whole seconds")
                project["poll_interval_seconds"] = args.every
            return project, prompt, common

        project, prompt, common_dir = load(args.command in ("start", "configure"))
        if args.command == "configure":
            return configure(project)
        if args.command == "start" and project.get("setup_required") and project["registered_board"]:
            # The verified identity still owns its assignments. The running scheduler
            # checks the missing file at admission and can finish previously reserved work.
            try:
                if project["tracker_endpoint"] == DEFAULT_ENDPOINT:
                    if not os.environ.get("LINEAR_API_KEY", "").strip():
                        read_profile_linear_key(project["id"])
                    if project["intake_owner"] == "symphony":
                        ensure_native_intake_owner(project, default_state_home() / "external-controller/routes.json")
                del project["setup_required"]
            except (ValueError, OSError):
                pass  # Keep the settings dashboard reachable until host prerequisites are ready.
        if args.command == "start" and (project.get("setup_required") or project["board_needs_verification"]):
            return start_setup(project, load, os.environ)
        settings = runtime_settings(project, os.environ)
        if args.command in ("next", "pickup"):
            result = coordinator_command(project, args.command, os.environ)
            print(json.dumps(result))
            return int(result["status"] == "unavailable")
        if args.command == "check":
            print(f"{project['name']} ({project['id']}) • {project['repository']} • Linear {project['linear_project']} • 127.0.0.1:{project['port']}")
            if project["shared_instructions"]:
                policy = project["delivery_policy"]
                promotion = "enabled" if policy["promote_backlog"] else "disabled"
                print(f"Intake owned by {project['intake_owner']} • {policy['completion']} delivery • Backlog promotion {promotion}")
            if "intake_settings" in project:
                print("Project intake settings •", Path(project["repository"]) / project["intake_settings"])
            return 0
        os.umask(0o077)
        return start(project, prompt, common_dir, settings, os.environ)
    except (OSError, UnicodeError, ValueError, http.client.HTTPException) as error:
        print(f"Symphony profile: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--save-workflow-settings":
        try:
            payload = json.loads(sys.argv[2])
            save_workflow_settings(payload["project"], payload["revision"], payload["board"], payload["enabled"])
        except (ValueError, KeyError, TypeError, OSError) as error:
            print(str(error), file=sys.stderr)
            sys.exit(1)
    else:
        sys.exit(main())
