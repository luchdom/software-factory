"""Publish and reconcile the exact Git tree authorized by a native issue handoff."""
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys

import symphony_github as gh
import symphony_reviews as reviews
import symphony_verify_source as source
import symphony_workspace as workspace


def prepare(project, job, registered):
    tree = Path(registered["workspace"])
    reviews.verify(Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex").resolve(), tree, job)
    base = gh.sha(registered["base"])
    tree_id = gh.snapshot_tree(source, tree, job["source"])
    gh.require(tree_id != gh.value(tree, "rev-parse", base + "^{tree}"), "No reviewed changes to publish.")
    # Repeating preparation after a crash must produce the same commit.
    date = job["receipt"]["finished_at"]
    author = {"GIT_AUTHOR_NAME": "Symphony", "GIT_AUTHOR_EMAIL": "symphony@localhost",
              "GIT_COMMITTER_NAME": "Symphony", "GIT_COMMITTER_EMAIL": "symphony@localhost",
              "GIT_AUTHOR_DATE": date, "GIT_COMMITTER_DATE": date}
    title = f'{job["identifier"]} {job["title"]}'
    head = gh.sha(gh.value(tree, "commit-tree", tree_id, "-p", base, extra=author, data=(title + "\n").encode()))
    ref = "refs/symphony/deliveries/" + job["binding"]["attempt_id"]
    gh.require(re.fullmatch(r"refs/symphony/deliveries/[\w-]{1,128}", ref), "Invalid delivery attempt.")
    existing = gh.git(tree, "rev-parse", "--verify", "--quiet", ref, check=False)
    if existing.returncode:
        gh.git(tree, "update-ref", ref, head, "0" * len(head))
    else:
        gh.require(existing.stdout.decode().strip() == head, "This attempt already sealed another Git revision.")
    return {"status": "prepared", "head": head, "tree": tree_id, "base": base}


def advance(project, job, registered, provider=None, *, observe=False):
    work = Path(registered["workspace"])
    branch, base = registered["branch"], project["base_branch"]
    head, tree, parent = (gh.sha(job[key]) for key in ("head", "tree", "base"))
    gh.require(branch != base and registered["base"] == parent and
               gh.value(work, "show", "-s", "--format=%T %P", head) == f"{tree} {parent}",
               "The signed-off revision differs from the registered issue and its base.")
    origin = project["origin"]
    gh.require(gh.value(work, "remote", "get-url", "--all", "origin").splitlines() == [origin]
               and gh.value(work, "remote", "get-url", "--push", "--all", "origin").splitlines() == [origin],
               "The configured fetch and push destinations must match the registered project origin.")
    provider = provider or gh.GitHub(work, origin)
    row = provider.pull(branch, base, head)
    target = gh.remote_head(work, base)
    if row:
        number = row["number"]
        url = f"https://{provider.host}/{provider.name}/pull/{number}"
        gh.require(type(number) is int and number > 0 and not row["isCrossRepository"]
                   and row["baseRefName"] == base and row["headRefName"] == branch
                   and row["headRefOid"] == head and row["url"].lower() == url.lower(),
                   "The pull request no longer matches this project and its approved revision.")
        if row["state"] == "MERGED":
            merge = gh.sha((row.get("mergeCommit") or {}).get("oid"))
            gh.require(target and provider.contains_tree(merge, target, tree),
                       "The merged revision or target history does not match the reviewed source.")
            return {"status": "merged", "pr": url, "merge": merge}
        gh.require(row["state"] == "OPEN", "The registered pull request was closed without merging.")
    gh.require(not observe, "Linear already shows Done without a confirmed merge for this revision.")
    if row and target == head:
        return {"status": "waiting", "detail": "Waiting for GitHub to record the pull request merge."}
    gh.require(target == parent, "The target branch changed. Rebase the work and repeat QA and reviews.")
    remote = gh.remote_head(work, branch)
    gh.require(remote in (None, head), "The published issue branch contains another revision.")
    if remote is None:
        gh.require(not row, "The pull request branch was deleted.")
        ref = "refs/heads/" + branch
        gh.git(work, "push", "--porcelain", f"--force-with-lease={ref}:", "origin", f"{head}:{ref}", remote=True)
    if row is None:
        provider.create(branch, base, job["identifier"] + " " + job["title"],
                        f'Implements {job["identifier"]}. The QA Engineer, Staff Engineer and Product Manager approved revision {head}.')
        return {"status": "progress", "detail": "Opened the pull request."}
    wait = gh.approved_checks(row, provider)
    if wait:
        return {"status": "waiting", "detail": wait}
    method = provider.method(base, parent)
    fresh = provider.pull(branch, base, head, number)
    if fresh != row or gh.remote_head(work, branch) != head or gh.remote_head(work, base) != parent:
        return {"status": "waiting", "detail": "The pull request changed. Checking it again."}
    if method == "fast-forward":
        gh.fast_forward(work, base, parent, head)
    else:
        provider.merge(number, head, method)
    return {"status": "progress", "detail": "Checking the merged revision on the remote base."}


def run(action, project, job):
    gh.require(project["intake_owner"] == "symphony" and project["coordinator_enabled"] is True
               and project["delivery_policy"]["completion"] == "merge" and project["workflow_digest"] == job["digest"],
               "The registered project or merge policy changed.")
    bound = job["binding"]
    registered = workspace.run("inspect", project, {"id": bound["issue_id"], "identifier": job["identifier"]})
    gh.require(all(registered[key] == bound[key] for key in ("workspace", "issue_id", "identifier", "workflow_id"))
               and bound["project_id"] == project["id"], "The worktree no longer matches this delivery.")
    if action == "prepare":
        return prepare(project, job, registered)
    gh.require(action in ("publish", "observe"), "Unknown delivery action.")
    return advance(project, job, registered, observe=action == "observe")


if __name__ == "__main__":
    workspace.clear_git_overrides()
    try:
        result = run(sys.argv[1], json.loads(sys.argv[2]), json.loads(sys.argv[3]))
    except gh.ServiceUnavailable as exc:
        result = {"status": "waiting", "detail": str(exc)}
    except (gh.LandingError, workspace.WorkspaceError, source.SourceUnavailable) as exc:
        result = {"status": "blocked", "detail": str(exc)[:320]}
    except (OSError, ValueError, KeyError, TypeError, IndexError, sqlite3.Error, subprocess.SubprocessError):
        result = {"status": "blocked", "detail": "The host could not verify delivery evidence, the Git registration, or the provider response."}
    print(json.dumps(result))
