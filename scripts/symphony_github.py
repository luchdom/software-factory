"""Git and GitHub operations for publishing a source-verified Symphony pull request."""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from urllib.parse import quote, urlsplit


class LandingError(Exception):
    """The owner or issue lead must reconcile a concrete discrepancy."""


class ServiceUnavailable(Exception):
    """A read or an unconfirmed write can be reconciled on a later tick."""


def require(condition, message):
    if not condition:
        raise LandingError(message)


def _command(argv, *, cwd, env=None, data=None, remote=False, check=True):
    try:
        result = subprocess.run(argv, cwd=cwd, env=env, input=data, capture_output=True, timeout=90)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ServiceUnavailable("The publication command could not confirm its result.") from exc
    if check and result.returncode:
        if remote:
            error = result.stderr.decode(errors="replace").lower()
            if any(
                text in error
                for text in (
                    "authentication failed",
                    "permission denied",
                    "not logged",
                    "http 401",
                    "resource not accessible",
                    "repository not found",
                )
            ):
                raise LandingError("The registered GitHub account cannot access this repository or operation.")
            if any(
                text in error
                for text in ("protected branch", "repository rule violations", "merge queue is required")
            ):
                raise LandingError(
                    "The repository refused publication under its branch rules. Check the PR for its required action."
                )
            raise ServiceUnavailable("The remote operation was not confirmed. The next check reconciles it.")
        raise LandingError("Git could not complete the local operation. Inspect the issue worktree.")
    return result


def _env(extra=None):
    keys = ("HOME", "PATH", "LANG", "TMPDIR", "USER", "SSH_AUTH_SOCK",
            "GH_CONFIG_DIR", "GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "XDG_CONFIG_HOME")
    env = {key: os.environ[key] for key in keys if key in os.environ}
    env.update(
        GIT_TERMINAL_PROMPT="0",
        GIT_NO_REPLACE_OBJECTS="1",
        GIT_OPTIONAL_LOCKS="0",
        GH_PROMPT_DISABLED="1",
        GH_NO_UPDATE_NOTIFIER="1",
    )
    if extra:
        env.update(extra)
    return env


def git(tree, *args, extra=None, data=None, check=True, remote=False):
    argv = [
        "git",
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "submodule.recurse=false",
        "-c",
        "push.followTags=false",
        *args,
    ]
    return _command(argv, cwd=tree, env=_env(extra), data=data, remote=remote, check=check)


def value(tree, *args, **opts):
    return git(tree, *args, **opts).stdout.decode().strip()


def sha(text):
    require(
        isinstance(text, str) and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", text),
        "Git returned an invalid object ID.",
    )
    return text


def ancestor(tree, older, newer):
    code = git(tree, "merge-base", "--is-ancestor", older, newer, check=False).returncode
    require(code in (0, 1), "Git could not establish commit ancestry.")
    return code == 0


def repo_name(origin):
    ssh = re.fullmatch(r"git@([A-Za-z0-9.-]+):([^:]+)", origin)
    if ssh:
        host, path = ssh.groups()
    else:
        url = urlsplit(origin)
        require(
            url.scheme in ("https", "ssh")
            and url.hostname
            and not url.password
            and not url.query
            and not url.fragment
            and url.port is None
            and url.username in (None, "git"),
            "The configured Git origin must identify a GitHub repository.",
        )
        host, path = url.hostname, url.path
    name = path.strip("/").removesuffix(".git")
    require(
        re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", name)
        and all(part not in (".", "..") for part in name.split("/")),
        "Invalid repository identity.",
    )
    return host.lower(), name


def snapshot_tree(vm, worktree, fingerprint):
    objects = value(worktree, "rev-parse", "--path-format=absolute", "--git-path", "objects")
    with tempfile.TemporaryDirectory(prefix="symphony-publish-") as tmp:
        private = Path(tmp).resolve()
        with vm.captured_checkout(worktree, private, fingerprint) as (snapshot, _):
            index = private / "publish-index"
            shutil.copyfile(snapshot / ".git/index", index)
            env = {
                "GIT_INDEX_FILE": str(index),
                "GIT_OBJECT_DIRECTORY": objects,
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CONFIG_GLOBAL": os.devnull,
            }
            git(snapshot, "-c", "core.autocrlf=false", "add", "--all", "--", ".", extra=env)
            return sha(value(snapshot, "write-tree", extra=env))


class GitHub:
    """GitHub endpoints always address the explicitly enrolled repository."""

    def __init__(self, tree, origin):
        self.tree = tree
        self.host, self.name = repo_name(origin)
        self.repo = f"{self.host}/{self.name}"
        self.fields = "number,url,state,baseRefName,baseRefOid,headRefName,headRefOid,isCrossRepository,isDraft,mergeable,mergeStateStatus,reviewDecision,autoMergeRequest,mergeCommit,statusCheckRollup"

    def gh(self, *args, data=None):
        return _command(["gh", *args], cwd=self.tree, env=_env(), data=data, remote=True).stdout

    def pull(self, branch, base, head, number=None):
        if number:
            return json.loads(
                self.gh("pr", "view", str(int(number)), "--repo", self.repo, "--json", self.fields)
            )
        rows = json.loads(
            self.gh(
                "pr",
                "list",
                "--repo",
                self.repo,
                "--head",
                branch,
                "--state",
                "all",
                "--limit",
                "100",
                "--json",
                self.fields,
            )
        )
        rows = [row for row in rows if not row["isCrossRepository"] and row["headRefName"] == branch]
        opened = [row for row in rows if row["state"] == "OPEN"]
        require(len(opened) <= 1, "Several open pull requests use the registered issue branch.")
        if opened:
            require(opened[0]["baseRefName"] == base, "An existing pull request targets a different branch.")
            return opened[0]
        return next((row for row in rows if row["baseRefName"] == base and row["headRefOid"] == head), None)

    def create(self, branch, base, title, body):
        with tempfile.NamedTemporaryFile("w", encoding="utf-8") as handle:
            handle.write(body)
            handle.flush()
            self.gh(
                "pr",
                "create",
                "--repo",
                self.repo,
                "--base",
                base,
                "--head",
                branch,
                "--title",
                title,
                "--body-file",
                handle.name,
            )

    def get_policy(self, endpoint):
        response = _command(
            ["gh", "api", "--hostname", self.host, f"repos/{self.name}{endpoint}"],
            cwd=self.tree,
            env=_env(),
            check=False,
        )
        try:
            data = json.loads(response.stdout)
        except (ValueError, UnicodeDecodeError):
            raise ServiceUnavailable("GitHub could not confirm the repository's branch policy.") from None
        return response.returncode, data

    def method(self, base, expected):
        status, repo = self.get_policy("")
        require(
            status == 0
            and repo.get("full_name", "").casefold() == self.name.casefold()
            and (repo.get("permissions") or {}).get("push") is True,
            "The enrolled GitHub account lacks confirmed ordinary write access to this repository.",
        )
        branch_path = "/branches/" + quote(base, safe="")
        status, branch = self.get_policy(branch_path)
        require(
            status == 0 and branch.get("name") == base and isinstance(branch.get("protected"), bool),
            "GitHub did not confirm the registered target branch's protection status.",
        )
        if (branch.get("commit") or {}).get("sha") != expected:
            raise ServiceUnavailable(
                "The target advanced during its policy check. The next tick reconciles it."
            )
        status, rules = self.get_policy("/rules/branches/" + quote(base, safe=""))
        plan_excludes_rules = (
            self.host == "github.com"
            and repo.get("visibility") == "private"
            and status != 0
            and isinstance(rules, dict)
            and str(rules.get("status")) == "403"
            and rules.get("message")
            == "Upgrade to GitHub Pro or make this repository public to enable this feature."
        )
        require(
            (status == 0 and isinstance(rules, list)) or plan_excludes_rules,
            "GitHub did not establish which active branch rules apply. Grant the controller read access to repository metadata.",
        )
        if not branch["protected"] and (plan_excludes_rules or not rules):
            require(
                (branch.get("protection") or {}).get("enabled", False) is False,
                "The provider returned conflicting branch protection evidence.",
            )
            require(
                repo.get("default_branch") == base,
                "GitHub recognizes indirect pull request merges only on the default branch. This target needs strict protected-branch checks.",
            )
            return "fast-forward"
        status, protection = self.get_policy(branch_path + "/protection")
        checks = protection.get("required_status_checks") or {} if status == 0 else {}
        admins = protection.get("enforce_admins") or {} if status == 0 else {}
        reviews = protection.get("required_pull_request_reviews") or {} if status == 0 else {}
        require(
            status == 0
            and checks.get("strict") is True
            and (checks.get("checks") or checks.get("contexts"))
            and admins.get("enabled") is True
            and not any((reviews.get("bypass_pull_request_allowances") or {}).values()),
            "The target is protected. Automatic merge needs a confirmed strict, up-to-date required check enforced for administrators without review bypasses. Inspect the branch rules and grant read access to its protection settings.",
        )
        for flag, name in (
            ("allow_squash_merge", "squash"),
            ("allow_merge_commit", "merge"),
            ("allow_rebase_merge", "rebase"),
        ):
            if repo.get(flag) is True:
                return name
        raise LandingError("The repository has no permitted merge method.")

    def required_checks(self, row):
        if not row.get("statusCheckRollup"):
            return []
        response = _command(
            [
                "gh",
                "pr",
                "checks",
                str(int(row["number"])),
                "--repo",
                self.repo,
                "--required",
                "--json",
                "name,bucket",
            ],
            cwd=self.tree,
            env=_env(),
            check=False,
        )
        if response.returncode:
            branch = row["headRefName"]
            if response.stderr.decode(errors="replace").strip() in (
                f"no required checks reported on the '{branch}' branch",
                f"no checks reported on the '{branch}' branch",
            ):
                return []
        try:
            checks = json.loads(response.stdout)
        except (ValueError, UnicodeDecodeError):
            checks = None
        if not isinstance(checks, list) or response.returncode not in (0, 1, 8) or (response.returncode and not checks):
            raise ServiceUnavailable("GitHub could not confirm which checks are required for this revision.")
        return checks

    def merge(self, number, head, method):
        response = json.loads(
            self.gh(
                "api",
                "--hostname",
                self.host,
                "--method",
                "PUT",
                f"repos/{self.name}/pulls/{int(number)}/merge",
                "-f",
                f"sha={head}",
                "-f",
                f"merge_method={method}",
            )
        )
        if response.get("merged") is not True:
            raise ServiceUnavailable("GitHub has not confirmed the merge. The PR will be read again.")

    def contains_tree(self, merge, target, tree):
        commit = json.loads(self.gh("api", "--hostname", self.host, f"repos/{self.name}/git/commits/{merge}"))
        if commit.get("sha") != merge or commit.get("tree", {}).get("sha") != tree:
            return False
        if merge == target:
            return True
        comparison = json.loads(
            self.gh("api", "--hostname", self.host, f"repos/{self.name}/compare/{merge}...{target}?per_page=1")
        )
        return (
            comparison.get("status") in ("ahead", "identical")
            and comparison.get("merge_base_commit", {}).get("sha") == merge
        )


def remote_head(tree, branch):
    ref = f"refs/heads/{branch}"
    lines = value(tree, "ls-remote", "--heads", "origin", ref, remote=True).splitlines()
    if not lines:
        return None
    require(len(lines) == 1 and lines[0].endswith("\t" + ref), "The remote branch identity is ambiguous.")
    return sha(lines[0].split("\t")[0])


def fast_forward(tree, base, expected, head):
    # A fully specified lease pins the old server-side object, including when another
    # writer moves the branch between Git's advertisement and its receive-pack update.
    # The ancestry invariant makes every possible successful update a fast-forward.
    expected, head = sha(expected), sha(head)
    require(
        expected != head and ancestor(tree, expected, head),
        "The verified PR head does not fast-forward the expected target.",
    )
    ref = f"refs/heads/{base}"
    git(
        tree,
        "push",
        "--porcelain",
        "--no-verify",
        f"--force-with-lease={ref}:{expected}",
        "origin",
        f"{head}:{ref}",
        remote=True,
    )


def approved_checks(row, provider):
    require(not row.get("isDraft"), "The pull request is a draft.")
    review = row.get("reviewDecision")
    require(review != "CHANGES_REQUESTED", "A required reviewer requested changes.")
    if review not in (None, "", "APPROVED"):
        return "Waiting for the repository's required approval."
    if row.get("mergeable") == "CONFLICTING" or row.get("mergeStateStatus") == "DIRTY":
        raise LandingError("GitHub reports a conflicting pull request.")
    for check in provider.required_checks(row):
        name = " ".join(str(check.get("name") or "GitHub check").split())[:150]
        if check.get("bucket") == "pending":
            return f"Waiting for required check {name}."
        require(check.get("bucket") in ("pass", "skipping"), f"Required check {name} failed or was canceled.")
    if row.get("mergeStateStatus") == "UNSTABLE" and not row.get("statusCheckRollup"):
        return "Waiting for GitHub to identify the nonpassing checks."
    if row.get("mergeable") != "MERGEABLE" or row.get("mergeStateStatus") not in (
        "CLEAN",
        "HAS_HOOKS",
        "UNSTABLE",
    ):
        return "Waiting for GitHub to confirm this revision satisfies the target branch rules."
    return None
