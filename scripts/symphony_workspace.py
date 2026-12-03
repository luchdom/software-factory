"""Prepare or inspect one Linear issue's registered product worktree on the host."""

from __future__ import annotations

import argparse
from contextlib import closing
import fcntl
from functools import lru_cache
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import stat
import subprocess
import sys
from types import SimpleNamespace
import uuid


class WorkspaceError(RuntimeError):
    pass


class WorkspaceUnprepared(WorkspaceError):
    """Host checks found no conflicting work; preparation can safely retry."""


def require(condition, message):
    if not condition:
        raise WorkspaceError(message)


def canonical(value):
    path = Path(value)
    require(path.is_absolute() and path.resolve() == path, f"Expected a canonical path: {path}")
    require(not any(char in str(path) for char in ("\n", "\r", "\x00")), "Invalid path")
    return path


def regular(path):
    canonical(path)
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, f"Expected a regular file: {path}")
    return path


def separate(first, second):
    return not (first.is_relative_to(second) or second.is_relative_to(first))


def git(root, *args, allowed=(0,)):
    result = subprocess.run(
        ["git", "--no-optional-locks", "-c", "core.hooksPath=/dev/null", "-C", str(root), *args],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=90,
        env={**os.environ, "GIT_TERMINAL_PROMPT": "0"},
    )
    require(result.returncode in allowed, f"Git {args[0]} failed (status {result.returncode})")
    return result


def git_text(root, *args):
    return os.fsdecode(git(root, *args).stdout).rstrip("\n")


def registered_trees(root):
    records = {}
    output = git(root, "worktree", "list", "--porcelain", "-z").stdout
    for entry in output.rstrip(b"\0").split(b"\0\0"):
        fields = {}
        for line in entry.split(b"\0"):
            key, _, value = os.fsdecode(line).partition(" ")
            fields[key] = value
        records[fields["worktree"]] = fields
    return records


def validate_repository(project, workspace):
    repo = canonical(project["repository"])
    trees = registered_trees(repo)
    require(next(iter(trees)) == str(repo), "Expected the product repository's main checkout")
    require(git_text(repo, "remote", "get-url", "origin") == project["origin"], "Wrong product origin")
    common = canonical(git_text(repo, "rev-parse", "--path-format=absolute", "--git-common-dir"))
    require(separate(common, canonical(project["state_root"])), "Profile state overlaps Git metadata")
    git(repo, "check-ref-format", "refs/heads/" + project["base_branch"])
    probe = str((workspace / "probe").relative_to(repo))
    rule = git_text(repo, "check-ignore", "-v", "--no-index", "--", probe).partition("\t")[0]
    require(rule.endswith(":/.ai/worktrees/"), "Ignore /.ai/worktrees/ in the product repository")
    git(repo, "check-ignore", "-q", "--no-index", "--", ".ai/work/ignore-probe/workflow.json")
    git(repo, "check-ignore", "-q", "--no-index", "--", ".ai/workflow.json", allowed=(1,))
    require(not git(repo, "ls-files", "-z", "--", ".ai/work", ".ai/worktrees").stdout,
            "Product artifacts and worktrees must be untracked")
    return common, trees


@lru_cache(maxsize=1)
def helper_api():
    # Load the host's installed registry implementation, never code from the product worktree.
    home = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex"))
    package = home / "skills" / "goal-to-delivery"
    require((package / "scripts/workflow_init.py").is_file(), "Install the Goal to Delivery skill on the host")
    sys.path.insert(0, str(package))
    from scripts.errors import DeliveryBaseError, ValidationError
    from scripts.identity import observe_repository_identity
    from scripts.state_home import derive_state_home
    from scripts.path_safety import validate_provider_key
    from scripts.registry import validate_descriptor_projection
    from scripts.workflow_init import ProviderObservedWork, WorkflowManager
    return SimpleNamespace(
        error=DeliveryBaseError, invalid=ValidationError, validate_key=validate_provider_key,
        validate_projection=validate_descriptor_projection, observed_work=ProviderObservedWork,
        manager=WorkflowManager, identity=observe_repository_identity, state_home=derive_state_home,
    )


def read_issue(issue, prepare):
    identifier = issue["identifier"]
    require(isinstance(identifier, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_]{0,47}-[1-9][0-9]{0,17}", identifier),
            "Expected a Linear issue identifier")
    issue_id = issue.get("id")
    if issue_id is not None or prepare:
        require(isinstance(issue_id, str) and str(uuid.UUID(issue_id)) == issue_id, "Expected a canonical Linear issue UUID")
    if prepare:
        require(isinstance(issue.get("title"), str) and issue["title"].strip(), "Missing issue title")
        require(isinstance(issue.get("state"), str) and issue["state"].strip(), "Missing issue state")
    return identifier, issue_id


def issue_paths(project, identifier):
    repo = canonical(project["repository"])
    state = canonical(project["state_root"])
    require(separate(repo, state), "Profile state must be outside the product repository")
    profile = project["id"]
    require(isinstance(profile, str) and re.fullmatch(r"[a-z0-9][a-z0-9-]{0,47}", profile), "Invalid profile ID")
    require(isinstance(project["linear_project"], str) and project["linear_project"].strip(), "Missing Linear project")
    branch = f"codex/{profile}/{identifier.lower()}"
    workspace = canonical(repo / ".ai" / "worktrees" / f"{profile}-{identifier.lower()}")
    return repo, canonical(state / ".symphony"), branch, workspace


def load_record(db, identifier, issue_id):
    rows = db.execute("SELECT intent FROM issues WHERE identifier = ? OR issue_id = ?", (identifier, issue_id)).fetchall()
    require(len(rows) <= 1, "Issue identity conflicts with another registration")
    return json.loads(rows[0][0]) if rows else None


def persist(db, record, *, create=False):
    values = (json.dumps(record, sort_keys=True), record["identifier"], record["issue_id"])
    with db:
        if create:
            db.execute("INSERT INTO issues (intent, identifier, issue_id) VALUES (?, ?, ?)", values)
        else:
            cursor = db.execute("UPDATE issues SET intent = ? WHERE identifier = ? AND issue_id = ?", values)
            require(cursor.rowcount == 1, "Lost host worktree intent")


def expected_scope(project, identifier, common, branch, workspace):
    return {
        "profile": project["id"], "linear_project": project["linear_project"], "repository": project["repository"],
        "repository_key": project["repository_key"], "origin": project["origin"], "common": str(common),
        "source_ref": "refs/heads/" + project["base_branch"], "identifier": identifier,
        "workspace": str(workspace), "branch": branch,
    }


def add_command(record):
    return ["git", "worktree", "add", "--lock", "--reason", record["lock_reason"], "-b",
            record["branch"], record["workspace"], record["base"]]


def new_intent(scope, repo, issue, registry, api, guidance):
    try:
        api.validate_key("linear", scope["identifier"])
        registration = "linear"
    except api.invalid:
        # Older toolkit versions recognize a fixed list of Linear team keys. The
        # host binds other real keys to an honest local workflow in the same registry.
        registration = "local"
    remote_ref = "refs/remotes/origin/" + scope["source_ref"].removeprefix("refs/heads/")
    git(repo, "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "origin", f"{scope['source_ref']}:{remote_ref}")
    base = git_text(repo, "rev-parse", "--verify", remote_ref + "^{commit}")
    require(re.fullmatch(r"(?:[0-9a-f]{40}|[0-9a-f]{64})", base), "Git did not return a full commit ID")
    for document in guidance:
        entry = git(repo, "ls-tree", "-z", base, "--", ":(literal)" + document).stdout
        require(entry.startswith((b"100644 blob ", b"100755 blob ")),
                f"Product guidance is missing or is not a regular file on the fetched base: {document}")
    token = secrets.token_hex(12)
    # The registry records this exact slug in the artifact path. It proves
    # ownership if allocation finishes before its workflow ID can be saved.
    slug = f"{issue_slug(scope['identifier'])}-{token}"
    record = {**scope, "issue_id": issue["id"], "title": issue["title"], "base": base,
              "registration": registration, "registry": str(registry.path), "slug": slug,
              "lock_reason": f"Symphony {token}", "ready": False}
    record["command"] = add_command(record)
    return record


def check_scope(record, scope, issue_id):
    require(all(record.get(key) == value for key, value in scope.items()), "Registered issue belongs to a different profile or repository")
    require(issue_id is None or record["issue_id"] == issue_id, "Provider UUID does not match the registered issue")
    require(record["command"] == add_command(record), "Git command no longer matches the host intent")


def assert_unused(repo, workspace, branch, trees):
    require(str(workspace) not in trees and not os.path.lexists(workspace), "Issue worktree path is already occupied")
    result = git(repo, "show-ref", "--verify", "--quiet", "refs/heads/" + branch, allowed=(0, 1))
    require(result.returncode == 1, "Issue branch already exists outside its registration")


def verify_tree(record, trees, *, fresh=False):
    workspace = canonical(record["workspace"])
    tree = trees.get(str(workspace), {})
    require(tree.get("locked") == record["lock_reason"] and tree.get("branch") == "refs/heads/" + record["branch"],
            "Worktree does not match its registered path, branch and lock")
    regular(workspace / ".git")
    root, common, admin, head = git_text(workspace, "rev-parse", "--path-format=absolute", "--show-toplevel",
                                         "--git-common-dir", "--absolute-git-dir", "HEAD").splitlines()
    require(root == str(workspace) and common == record["common"] and head == tree["HEAD"], "Git worktree identity changed")
    admin = canonical(admin)
    require(admin.parent == Path(common) / "worktrees", "Unexpected Git worktree metadata")
    backlink = regular(admin / "gitdir").read_text().rstrip("\n")
    require((admin / backlink).resolve() == workspace / ".git", "Git worktree backpointer changed")
    if fresh:
        require(head == record["base"], "New worktree has the wrong base commit")
    else:
        git(workspace, "merge-base", "--is-ancestor", record["base"], head)


def validate_descriptor(record, descriptor):
    path = canonical(descriptor["artifactFolder"])
    require(path.parent == Path(record["repository"]) / ".ai" / "work", "Artifact folder is outside the product repository")
    regular(path / "workflow.json")
    native = record["registration"] == "linear"
    tracking = {"provider": "linear", "externalId": record["identifier"]} if native else {"provider": "none", "externalId": None}
    expected = {"repositoryRoot": record["repository"], "repositoryKey": record["repository_key"],
                "completionBoundary": "working-tree", "slug": record["slug"], "tracking": tracking,
                "workSource": record["registration"], "workflow": "autonomous" if native else "semi-autonomous"}
    if native:
        expected["workKey"] = record["identifier"]
    if "workflow_id" in record:
        expected.update(workflowId=record["workflow_id"], artifactFolder=record["artifact_folder"])
    require(all(descriptor.get(key) == value for key, value in expected.items()),
            "Registered artifact identity or delivery policy changed")


def issue_slug(identifier):
    return re.sub(r"[^a-z0-9]+", "-", identifier.lower())[:22].rstrip("-")


def issue_artifact(path, identifier):
    parts = Path(path).name.split("--")
    return len(parts) == 3 and (parts[1] == identifier or
                                re.fullmatch(re.escape(issue_slug(identifier)) + r"-[a-f0-9]{24}", parts[2]))


def owned_reservation(entries, identifier, slug=None):
    matching = [entry for entry in entries
                if entry["externalId"] == identifier or issue_artifact(entry["artifactPath"], identifier)]
    require(len(matching) <= 1, "More than one workflow already owns this issue key")
    if matching:
        entry = matching[0]
        require(slug and Path(entry["artifactPath"]).name.split("--")[2:3] == [slug],
                "Another workflow already owns this issue key")
        return entry
    return None


def allocate_or_resume(manager, api, record):
    if "workflow_id" in record:
        return manager.resume(workflow_id=record["workflow_id"])
    # Only this host's private reservation can be resumed after an interruption.
    with manager.registry.mutex():
        entries = manager.registry.load_unlocked()["workflows"].values()
        entry = owned_reservation(entries, record["identifier"], record["slug"])
    if entry:
        return manager.resume(workflow_id=entry["workflowId"])
    opts = {"goal": record["title"], "completion_boundary": "working-tree", "display_title": record["slug"]}
    if record["registration"] == "local":
        return manager.initialize_local(workflow="semi-autonomous", **opts)
    observation = api.observed_work("linear", record["identifier"], record["issue_id"])
    return manager.initialize_provider(observed_work=observation, workflow="autonomous", **opts)


def binding(record):
    return {key: record[key] for key in ("workspace", "artifact_folder", "workflow_id", "issue_id", "identifier", "branch", "base")}


def prepare(db, project, issue, paths, identifier, issue_id, api):
    repo, _, branch, workspace = paths
    record = load_record(db, identifier, issue_id)
    common, trees = validate_repository(project, workspace)
    scope = expected_scope(project, identifier, common, branch, workspace)
    if record:
        check_scope(record, scope, issue_id)
    else:
        ready_state = project["delivery_policy"]["states"]["todo"] if "delivery_policy" in project else "Todo"
        require(isinstance(ready_state, str) and ready_state.strip() == ready_state and bool(ready_state),
                "The project needs a valid ready state for fresh work")
        require(issue["state"].strip().casefold() == ready_state.casefold(),
                f"Fresh work requires an eligible {ready_state} issue")
        assert_unused(repo, workspace, branch, trees)
    manager = api.manager(repo, repository_key=project["repository_key"])
    if record is None:
        record = new_intent(scope, repo, issue, manager.registry, api, project.get("guidance", []))
        persist(db, record, create=True)
    require(str(manager.registry.path) == record["registry"], "Delivery registry state home changed")
    descriptor = allocate_or_resume(manager, api, record)
    validate_descriptor(record, descriptor)
    if "workflow_id" not in record:
        record.update(workflow_id=descriptor["workflowId"], artifact_folder=descriptor["artifactFolder"])
        persist(db, record)
    if str(workspace) not in trees:
        require(not record["ready"], "Registered worktree disappeared; inspect the retained issue work")
        assert_unused(repo, workspace, branch, trees)
        workspace.parent.mkdir(parents=True, exist_ok=True)
        canonical(workspace)
        git(repo, *record["command"][1:])
        trees = registered_trees(repo)
    verify_tree(record, trees, fresh=not record["ready"])
    if not record["ready"]:
        record["ready"] = True
        persist(db, record)
    return binding(record)


def validate_registered_artifacts(record, entry, api):
    descriptor_path = regular(Path(entry["artifactPath"]) / "workflow.json")
    descriptor = json.loads(descriptor_path.read_bytes())
    validate_descriptor(record, descriptor)
    api.validate_projection(entry, descriptor)


def verify_unprepared(record, project, repo, workspace, branch, common, trees, identifier, issue_id, api):
    require(issue_id is not None, "Recovery requires the provider UUID")
    registry_path = canonical(api.state_home(api.identity(repo)).repository / "registry.json")
    if record:
        check_scope(record, expected_scope(project, identifier, common, branch, workspace), issue_id)
        require(str(registry_path) == record["registry"], "Delivery registry state home changed")
    if record and str(workspace) in trees:
        verify_tree(record, trees, fresh=True)
    else:
        assert_unused(repo, workspace, branch, trees)

    entries = []
    if record or os.path.lexists(registry_path):
        entries = json.loads(regular(registry_path).read_bytes())["workflows"].values()
    entry = owned_reservation(entries, identifier, record["slug"] if record else None)
    if record and "workflow_id" in record:
        require(entry and entry["workflowId"] == record["workflow_id"], "Missing or mismatched delivery registration")
    if entry:
        validate_registered_artifacts(record, entry, api)
    work = canonical(repo / ".ai/work")
    if work.exists():
        for folder in work.iterdir():
            if issue_artifact(folder, identifier):
                require(entry and str(folder) == entry["artifactPath"], "An unregistered issue artifact folder exists")
    raise WorkspaceUnprepared("Issue workspace preparation can safely retry")


def inspect(db, project, paths, identifier, issue_id, api, *, recovery=False):
    repo, _, branch, workspace = paths
    record = load_record(db, identifier, issue_id) if db is not None else None
    if not recovery:
        require(record and record["ready"], "No completed issue workspace registration")
    common, trees = validate_repository(project, workspace)
    if not record or not record["ready"]:
        verify_unprepared(record, project, repo, workspace, branch, common, trees, identifier, issue_id, api)
    check_scope(record, expected_scope(project, identifier, common, branch, workspace), issue_id)
    verify_tree(record, trees)
    registry = json.loads(regular(Path(record["registry"])).read_bytes())
    validate_registered_artifacts(record, registry["workflows"][record["workflow_id"]], api)
    return binding(record)


def run(action, project, issue):
    identifier, issue_id = read_issue(issue, action == "prepare")
    paths = issue_paths(project, identifier)
    directory = paths[1]
    database = canonical(directory / "issue-workspaces.sqlite3")
    if action == "inspect" and not os.path.lexists(database):
        raise WorkspaceError("No completed issue workspace registration")
    api = helper_api()
    try:
        if action in ("inspect", "inspect-recovery"):
            recovery = action == "inspect-recovery"
            if not os.path.lexists(database):
                return inspect(None, project, paths, identifier, issue_id, api, recovery=recovery)
            regular(database)
            with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)) as db:
                return inspect(db, project, paths, identifier, issue_id, api, recovery=recovery)
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        mode = directory.stat()
        require(mode.st_uid == os.geteuid() and mode.st_mode & 0o077 == 0, "Profile workspace state must be private")
        lock = canonical(directory / "issue-workspaces.lock")
        with lock.open("a+b") as locked:
            regular(lock)
            fcntl.flock(locked.fileno(), fcntl.LOCK_EX)
            if os.path.lexists(database):
                regular(database)
            with closing(sqlite3.connect(database)) as db:
                db.execute("CREATE TABLE IF NOT EXISTS issues (identifier TEXT PRIMARY KEY, issue_id TEXT NOT NULL UNIQUE, intent TEXT NOT NULL)")
                return prepare(db, project, issue, paths, identifier, issue_id, api)
    except api.error as exc:
        raise WorkspaceError(str(exc)) from exc


def clear_git_overrides():
    # A caller running inside another Git hook can export checkout or index
    # overrides. Every Git command, including the toolkit's, must use the target.
    for name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_NAMESPACE",
                 "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES"):
        os.environ.pop(name, None)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "inspect", "inspect-recovery"))
    parser.add_argument("project")
    parser.add_argument("issue")
    args = parser.parse_args()
    os.umask(0o077)
    clear_git_overrides()
    try:
        result = run(args.action, json.loads(args.project), json.loads(args.issue))
        print(json.dumps(result))
        return 0
    except WorkspaceUnprepared as exc:
        print(str(exc), file=sys.stderr)
        return 3
    except (WorkspaceError, OSError, ValueError, TypeError, KeyError, sqlite3.Error, subprocess.TimeoutExpired) as exc:
        print(f"Could not {args.action} issue workspace: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
