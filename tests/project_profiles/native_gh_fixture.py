#!/usr/bin/env python3
"""Serve GitHub metadata for one local bare Git repository. No network access."""
import json
from pathlib import Path
import subprocess
import sys

root = Path(__file__).resolve().parent.parent
remote = root / "transit.git"
state = root / "fixture-prs.json"
name = "fixture/transit"
args = sys.argv[1:]
repo = "github-fixture.invalid/" + name
rows = json.loads(state.read_text()) if state.exists() else []

def git(*command):
    return subprocess.check_output(["git", "--git-dir", str(remote), *command], text=True).strip()

def render(row):
    head = row["headRefOid"]
    merged = subprocess.run(["git", "--git-dir", str(remote), "merge-base", "--is-ancestor", head, "main"]).returncode == 0
    return {**row, "state": "MERGED" if merged else "OPEN", "mergeCommit": {"oid": head} if merged else None,
            "mergeable": "MERGEABLE", "mergeStateStatus": "BLOCKED" if (root / "ci-pending").exists() else "CLEAN",
            "baseRefOid": git("rev-parse", "main"), "isDraft": False, "statusCheckRollup": [], "reviewDecision": ""}

if args[:2] == ["pr", "create"]:
    assert args[args.index("--repo")+1] == repo and args[args.index("--base")+1] == "main"
    branch = args[args.index("--head")+1]
    assert not any(row["headRefName"] == branch for row in rows)
    n = len(rows)+1
    rows.append(dict(number=n, url=f"https://{repo}/pull/{n}", headRefName=branch, baseRefName="main",
                     isCrossRepository=False, headRefOid=git("rev-parse", f"refs/heads/{branch}")))
    state.write_text(json.dumps(rows))
    print(rows[-1]["url"])
elif args[:2] == ["pr", "list"]:
    print(json.dumps([render(row) for row in rows if row["headRefName"] == args[args.index("--head")+1]]))
elif args[:2] == ["pr", "view"]:
    print(json.dumps(render(rows[int(args[2])-1])))
elif args[0] == "api":
    assert args[1:3] == ["--hostname", "github-fixture.invalid"]
    endpoint = args[-1].removeprefix("repos/" + name)
    if endpoint == "":
        data = dict(full_name=name, default_branch="main", permissions={"push": True})
    elif endpoint == "/branches/main":
        data = dict(name="main", protected=False, commit={"sha": git("rev-parse", "main")})
    elif endpoint == "/rules/branches/main":
        data = []
    elif endpoint.startswith("/git/commits/"):
        sha = endpoint.split("/")[-1]
        data = {"sha": sha, "tree": {"sha": git("show", "-s", "--format=%T", sha)}}
    else:
        raise AssertionError(endpoint)
    print(json.dumps(data))
else:
    raise AssertionError(args[:2])
