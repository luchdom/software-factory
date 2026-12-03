"""Managed profile setup and private reusable Linear connections."""

import hashlib
import hmac
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import stat
import string
import tempfile
from urllib.parse import urlsplit

import symphony_project as launcher


PROFILE_FIELDS = launcher.REQUIRED | launcher.OPTIONAL
DETAIL_FIELDS = {"connection_id", "linear_id", "linear_name", "linear_url"}
DRAFT_FIELDS = {"inspection", "validation", "promote_backlog"}
IGNORE_RULES = ("/.ai/work/", "/.ai/worktrees/")
STATE_TYPES = {
    "backlog": "backlog",
    "todo": "unstarted",
    "active": "started",
    "review": "started",
    "done": "completed",
}
READ_PROJECT = """query SymphonyManagerProject($projectSlug: String!) {
  project(id: $projectSlug) {
    id slugId name url archivedAt
    teams(first: 25) {
      pageInfo { hasNextPage }
      nodes {
        states(first: 50) {
          pageInfo { hasNextPage }
          nodes { name type }
        }
      }
    }
  }
}"""
READ_CONNECTION = "query SymphonyManagerConnection { viewer { id } }"


def encode(value):
    return json.dumps(value, ensure_ascii=False, allow_nan=False, sort_keys=True, separators=(",", ":")).encode()


def read_file(path, limit, *, private=False):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size > limit
                or (private and (info.st_uid != os.getuid() or info.st_mode & 0o077))):
            raise ValueError(f"Unsafe {path.name} file.")
        data = stream.read(limit + 1)
        if len(data) > limit:
            raise ValueError(f"{path.name} is too large.")
        return data, stat.S_IMODE(info.st_mode) & 0o777


def write_file(path, data, *, mode=0o600, create=False, check=None):
    descriptor, name = tempfile.mkstemp(prefix=".symphony-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "wb") as stream:
            os.fchmod(stream.fileno(), mode)
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        if check:
            check()
        if create:
            os.link(name, path)
        else:
            os.replace(name, path)
        directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        Path(name).unlink(missing_ok=True)


def project_slug(value):
    value = launcher.text_value(value, "Linear project URL or slug")
    if launcher.valid_board(value):
        return value
    if parts := linear_project_path(value):
        # Linear URLs end the project segment with its immutable short slug ID.
        suffix = re.search(r"-([a-f0-9]{12})$", parts[2])
        slug = suffix[1] if suffix else parts[2]
        if launcher.valid_board(slug):
            return slug
    raise ValueError("Enter a Linear project URL or the slug ID at the end of that URL.")


def connection_name(value):
    name = launcher.text_value(value, "Connection name")
    if len(name) > 96:
        raise ValueError("Enter a connection name of at most 96 characters.")
    return name


def linear_project_path(value):
    if not isinstance(value, str):
        return None
    address = urlsplit(value)
    parts = address.path.strip("/").split("/")
    if (address.scheme == "https" and address.netloc == "linear.app" and len(parts) >= 3
            and parts[0] and parts[1] == "project"):
        return parts
    return None


def default_base(repository):
    remote = launcher.git(
        repository, "symbolic-ref", "--short", "--quiet", "refs/remotes/origin/HEAD", accepted=(0, 1),
    ).stdout.decode().strip()
    if not remote:
        remote = launcher.git(
            repository, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}", accepted=(0, 128),
        ).stdout.decode().strip()
    if not remote.startswith("origin/"):
        raise ValueError("Fetch the repository's origin and set its default branch before setup.")
    return remote.removeprefix("origin/")


def verify_base(repository, base):
    base = launcher.text_value(base, "Base branch")
    if base.startswith(("-", "refs/")) or base == "HEAD" or "@{" in base:
        raise ValueError("Select a branch on the repository's origin.")
    launcher.git(repository, "check-ref-format", "refs/heads/" + base)
    return launcher.git(
        repository, "rev-parse", "--verify", "--end-of-options", f"refs/remotes/origin/{base}^{{commit}}",
    ).stdout.decode().strip()


def workflow_file(repository):
    try:
        with launcher.settings_directory(repository) as (_, directory):
            return launcher.read_settings_bytes(directory)
    except FileNotFoundError:
        return None
    except OSError as error:
        raise ValueError("Check that .ai/workflow.json is a regular file in the main checkout.") from error


def ignore_file(repository):
    try:
        return read_file(repository / ".gitignore", 1_048_576)
    except FileNotFoundError:
        return None, 0o644
    except OSError as error:
        raise ValueError("Check that the repository's .gitignore is a regular file.") from error


def missing_ignores(repository):
    missing = []
    for rule in IGNORE_RULES:
        relative = rule.strip("/")
        path = repository / relative
        if path != path.resolve() or launcher.git(repository, "ls-files", "-z", "--", relative).stdout:
            raise ValueError(f"Remove tracked files or symlinks from {relative} before setup.")
        output = launcher.git(repository, "check-ignore", "--no-index", "-v", "--",
                              f"{relative}/symphony-check/file", accepted=(0, 1))
        match = output.stdout.split(b"\t", 1)[0].rsplit(b":", 1)[-1]
        if output.returncode or match.startswith(b"!") or (rule == IGNORE_RULES[1] and match != rule.encode()):
            missing.append(rule)
    if launcher.git(repository, "check-ignore", "--no-index", "--quiet", "--", launcher.WORKFLOW_SETTINGS,
                    accepted=(0, 1)).returncode == 0:
        raise ValueError("Adjust the ignore rules so .ai/workflow.json is visible to Git.")
    return missing


def connection_nodes(value):
    if (not isinstance(value, dict) or value.get("pageInfo") != {"hasNextPage": False}
            or not isinstance(value.get("nodes"), list)
            or not all(isinstance(node, dict) for node in value["nodes"])):
        raise ValueError("Linear could not confirm every team and its workflow states.")
    return value["nodes"]


class ProfileStore:
    """Keep browser-safe records apart from credentials and immutable launch inputs."""

    def __init__(self, root, source=launcher.SYMPHONY, tracker_endpoint=launcher.DEFAULT_ENDPOINT):
        self.root = launcher.physical_path(str(root), "Project manager state")
        self.source = launcher.physical_path(str(source), "Symphony source")
        if tracker_endpoint != launcher.DEFAULT_ENDPOINT:
            address = urlsplit(tracker_endpoint)
            if (address.scheme != "http" or address.hostname not in {"127.0.0.1", "::1"}
                    or not address.port or address.username or address.password or address.query or address.fragment):
                raise ValueError("Use Linear's API or a loopback test endpoint.")
        self.tracker_endpoint = tracker_endpoint
        self.records = self.root / "profiles"
        self.connections = self.root / "connections"
        self.keys = self.root / "keys"
        self.launch = self.root / "launch"
        for directory in (self.root, self.records, self.connections, self.keys, self.launch):
            launcher.private_dir(directory)
        self._signing_key = secrets.token_bytes(32)

    def _record_path(self, directory, identifier, extension=".json"):
        if not isinstance(identifier, str) or not launcher.SLUG.fullmatch(identifier):
            raise ValueError("Select a valid saved profile or connection.")
        return directory / (identifier + extension)

    def _record(self, path):
        try:
            raw, _ = read_file(path, launcher.MAX_SETTINGS_BYTES, private=True)
        except OSError as error:
            raise ValueError("The selected local profile or connection is unavailable.") from error
        saved = launcher.read_settings_object(raw)
        if not isinstance(saved, dict) or saved.get("id") != path.stem:
            raise ValueError("The saved profile or connection has an invalid identity.")
        return saved

    def _saved_profile(self, identifier):
        saved = self._record(self._record_path(self.records, identifier))
        return {field: value for field, value in saved.items() if field in PROFILE_FIELDS | DETAIL_FIELDS}

    def _saved_profiles(self):
        return [self._saved_profile(path.stem) for path in sorted(self.records.glob("*.json"))]

    @staticmethod
    def _with_current_promotion(profile):
        try:
            path = launcher.physical_path(profile["repository"], "Repository")
            content = workflow_file(path)
            if content is None:
                return {**profile, "promote_backlog": None}
            _, promotion = launcher.workflow_values(
                launcher.read_settings_object(content), profile["repository_key"], profile["linear_project"],
            )
        except ValueError:
            promotion = None
        return {**profile, "promote_backlog": promotion}

    def list_profiles(self):
        return [self._with_current_promotion(profile) for profile in self._saved_profiles()]

    def get_profile(self, identifier):
        return self._with_current_promotion(self._saved_profile(identifier))

    def list_connections(self):
        records = (self._record(path) for path in sorted(self.connections.glob("*.json")))
        return [{"id": record["id"], "name": record["name"]} for record in records]

    def add_connection(self, name, key):
        name = connection_name(name)
        key = launcher.text_value(key, "Linear API key")
        if len(key) > launcher.MAX_LINEAR_KEY_BYTES or any(c not in string.printable or c.isspace() for c in key):
            raise ValueError("Enter a valid Linear API key.")
        viewer = self._linear(key, READ_CONNECTION, {}).get("viewer")
        if not isinstance(viewer, dict) or not viewer.get("id"):
            raise ValueError("Linear could not verify this connection.")
        connection = {"id": secrets.token_hex(16), "name": name}
        identifier = connection["id"]
        key_file = self._record_path(self.keys, identifier, ".key")
        record = self._record_path(self.connections, identifier)
        write_file(key_file, key.encode(), create=True)
        try:
            write_file(record, encode(connection) + b"\n", create=True)
        except OSError:
            if not record.exists():
                key_file.unlink(missing_ok=True)
            raise
        return connection

    def rename_connection(self, identifier, name, previous_name):
        name = connection_name(name)
        path = self._record_path(self.connections, identifier)
        record = self._record(path)
        if record["name"] != previous_name:
            raise ValueError("The connection name changed. Open Edit again.")
        if name != previous_name:
            write_file(path, encode({**record, "name": name}) + b"\n")

    def key_path(self, connection_id):
        self._record(self._record_path(self.connections, connection_id))
        path = self._record_path(self.keys, connection_id, ".key")
        if path != path.resolve():
            raise ValueError("The saved Linear key file is unsafe.")
        return path

    def read_key(self, connection_id):
        try:
            raw, _ = read_file(self.key_path(connection_id), launcher.MAX_LINEAR_KEY_BYTES, private=True)
            return launcher.text_value(raw.decode("ascii"), "Saved Linear API key")
        except (OSError, UnicodeError) as error:
            raise ValueError("The saved Linear key is unavailable. Choose another connection.") from error

    def _linear(self, key, query, variables):
        address = urlsplit(self.tracker_endpoint)
        transport = http.client.HTTPSConnection if address.scheme == "https" else http.client.HTTPConnection
        connection = transport(address.hostname, address.port, timeout=5)
        try:
            body = encode({"query": query, "variables": variables})
            connection.request("POST", address.path or "/", body, {"Authorization": key, "Content-Type": "application/json"})
            response = connection.getresponse()
            if response.status in (401, 403):
                raise ValueError("Linear denied this connection. Check the saved API key and project access.")
            if response.status != 200:
                raise ValueError("Linear is unavailable. Try validating again.")
            raw = response.read(262_145)
            if len(raw) > 262_144:
                raise ValueError("Linear's validation response was too large.")
            payload = json.loads(raw)
            if not isinstance(payload, dict) or not isinstance(payload.get("data"), dict) or payload.get("errors"):
                raise ValueError("Linear could not confirm the requested information. Check project access.")
            return payload["data"]
        except (OSError, http.client.HTTPException, json.JSONDecodeError, UnicodeDecodeError, RecursionError) as error:
            raise ValueError("Linear is unavailable. Try validating again.") from error
        finally:
            connection.close()

    def _proof(self, *values):
        return hmac.new(self._signing_key, encode(values), hashlib.sha256).hexdigest()

    def _stored_defaults(self, repository, profiles):
        for record in profiles:
            if record.get("repository") == str(repository):
                return record
        for path in sorted((self.source / "profiles").glob("*.json")):
            if path.is_symlink():
                continue
            profile = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=launcher.profile_object)
            if (isinstance(profile, dict) and isinstance(profile.get("repository"), str)
                    and Path(profile["repository"]).expanduser() == repository):
                return {field: value for field, value in profile.items() if field in PROFILE_FIELDS}
        return {}

    def _inspect(self, repository):
        repo = launcher.physical_path(repository, "Repository")
        if self.root.is_relative_to(repo) or self.root.is_relative_to(self.source):
            raise ValueError("Keep the profile and credentials outside the product and Symphony checkouts.")
        trees = launcher.git(repo, "worktree", "list", "--porcelain", "-z").stdout.split(b"\0")
        if not trees or trees[0] != b"worktree " + os.fsencode(repo):
            raise ValueError("Choose the primary Git checkout.")
        origin = launcher.text_value(launcher.git(repo, "remote", "get-url", "origin").stdout.decode().rstrip("\n"), "Origin")
        remote = urlsplit(origin)
        if remote.query or remote.fragment or remote.password or (remote.scheme in ("http", "https") and remote.username):
            raise ValueError("Use an origin without credentials, query or fragment.")
        if not (remote.scheme in {"https", "ssh", "file"} or Path(origin).is_absolute()
                or re.fullmatch(r"git@[^: /]+:[^ ]+", origin)):
            raise ValueError("Origin must be an HTTPS, SSH or local Git repository.")

        profiles = self._saved_profiles()
        defaults = self._stored_defaults(repo, profiles)
        if defaults and defaults.get("origin") != origin:
            raise ValueError("The checkout's origin differs from its registered project profile.")
        base = defaults.get("base_branch") or default_base(repo)
        tip = verify_base(repo, base)
        raw = workflow_file(repo)
        ignored, _ = ignore_file(repo)
        missing = missing_ignores(repo)
        identifier = re.sub(r"[^a-z0-9]+", "-", repo.name.lower()).strip("-")[:48].rstrip("-")
        workflow_error = None
        existing = None
        if raw is not None:
            try:
                existing = launcher.read_settings_object(raw)
            except launcher.ProjectSettingsError as error:
                if not defaults.get("linear_id"):
                    raise
                workflow_error = str(error)
        key = defaults.get("repository_key", existing.get("repositoryKey") if isinstance(existing, dict) else identifier)
        if not isinstance(key, str) or not launcher.SLUG.fullmatch(key):
            raise ValueError("The checkout needs a valid repository key.")
        board, promotion = defaults.get("linear_project", ""), False
        if raw is not None and not workflow_error:
            try:
                board, promotion = launcher.workflow_values(existing, key, board)
            except launcher.ProjectSettingsError as error:
                if not defaults.get("linear_id"):
                    raise
                workflow_error = str(error)
        used_ports = {record["port"] for record in profiles}
        port = next(candidate for candidate in range(4101, 65536) if candidate not in used_ports)
        connections = self.list_connections()
        draft = {
            "id": key, "name": repo.name, "repository_key": key, "port": port,
            "workflow": "software-factory-v1.md", "intake_owner": "symphony",
            "delivery_policy": {"completion": "working-tree"}, "guidance": [],
            "connection_id": connections[0]["id"] if len(connections) == 1 else "",
            **defaults,
            "repository": str(repo), "origin": origin, "base_branch": base,
            "linear_project": board or defaults.get("linear_project", ""), "promote_backlog": promotion,
        }
        workflow_revision = "missing" if raw is None else hashlib.sha256(raw).hexdigest()
        ignore_revision = None if ignored is None else hashlib.sha256(ignored).hexdigest()
        draft["inspection"] = self._proof("inspection", str(repo), origin, base, tip, defaults,
                                          workflow_revision, ignore_revision, missing)
        return {"draft": draft, "missing_ignore": missing, "workflow_exists": raw is not None,
                "workflow_error": workflow_error}, raw, ignored

    def inspect(self, repository):
        view, _, _ = self._inspect(repository)
        return view

    def _draft(self, draft):
        if (not isinstance(draft, dict) or draft.keys() - PROFILE_FIELDS - DETAIL_FIELDS - DRAFT_FIELDS
                or not launcher.REQUIRED <= draft.keys() or type(draft.get("promote_backlog")) is not bool):
            raise ValueError("The project draft has missing or unknown fields. Inspect the checkout again.")
        for field in ("inspection", "validation"):
            if field in draft and (not isinstance(draft[field], str) or not re.fullmatch("[a-f0-9]{64}", draft[field])):
                raise ValueError("Inspect and validate the project draft again.")
        profile = {field: draft[field] for field in PROFILE_FIELDS & draft.keys()}
        for field in launcher.REQUIRED - {"port"}:
            launcher.text_value(profile[field], field)
        for field in ("id", "repository_key"):
            self._record_path(self.records, profile[field])
        if type(profile["port"]) is not int or not 1 <= profile["port"] <= 65535:
            raise ValueError("Choose an unused dashboard port between 1 and 65535.")
        interval = profile.get("poll_interval_seconds", 30)
        if type(interval) is not int or not 1 <= interval <= 3600:
            raise ValueError("Set the polling interval between 1 and 3600 seconds.")
        guidance = profile.get("guidance", [])
        verification = profile.get("verification", [])
        if not isinstance(guidance, list) or not isinstance(verification, list):
            raise ValueError("Product guidance and verification arguments must be lists.")
        for path in guidance:
            launcher.relative_path(path, "Product guidance")
        for argument in verification:
            launcher.text_value(argument, "Verification argument")
        if "intake_settings" in profile:
            previous = launcher.relative_path(profile["intake_settings"], "Previous intake settings")
            if previous.parent != Path(".ai") or previous.suffix != ".json":
                raise ValueError("Previous intake settings must name a JSON file directly under .ai.")
        profile["linear_project"] = project_slug(profile.get("linear_project"))
        # The portable file is the sole source of Backlog promotion.
        policy = profile.get("delivery_policy", {})
        if not isinstance(policy, dict):
            raise ValueError("Choose a valid delivery policy.")
        profile["delivery_policy"] = {field: value for field, value in policy.items() if field != "promote_backlog"}
        workflow = self.source / "workflows" / launcher.relative_path(profile.get("workflow"), "Workflow")
        if workflow != workflow.resolve() or workflow.suffix != ".md" or not workflow.is_file():
            raise ValueError("Select a shared workflow from Symphony's workflows directory.")
        content = workflow.read_bytes()
        _, reporting, definition = launcher.parse_workflow(content.decode("utf-8"))
        owner, effective = launcher.resolve_delivery(
            {**profile, "delivery_policy": {**profile["delivery_policy"], "promote_backlog": draft["promote_backlog"]}},
            definition,
        )
        if "automatic_verification" in profile:
            launcher.validate_automatic_verification(profile["automatic_verification"], reporting)
        if owner == "symphony" and effective["completion"] == "merge":
            required = {"qa": "qa", "review": "staff-engineer", "evaluate": "product-manager", "handoff": "coordinator"}
            teams = {stage["id"]: stage["team"] for stage in reporting["stages"]}
            if (profile["automatic_verification"]["stage"] != "qa" or list(teams)[-4:] != list(required)
                    or any(role not in teams.get(stage, []) for stage, role in required.items())):
                raise ValueError("Native merge requires QA host checks and the QA, review, evaluate and handoff stages.")
        return {**profile, "intake_owner": owner}, effective, hashlib.sha256(content).hexdigest()

    def validate(self, draft):
        profile, policy, workflow_revision = self._draft(draft)
        slug = profile["linear_project"]
        key = self.read_key(draft.get("connection_id"))
        project = self._linear(key, READ_PROJECT, {"projectSlug": slug}).get("project")
        if not isinstance(project, dict) or project.get("slugId") != slug or project.get("archivedAt"):
            raise ValueError("This Linear connection could not confirm the selected active project.")
        identity = launcher.text_value(project.get("id"), "Linear project identity")
        name = launcher.text_value(project.get("name"), "Linear project name")
        url = project.get("url")
        if not linear_project_path(url) or project_slug(url) != slug:
            raise ValueError("Linear returned an unexpected project link.")
        required = {label: STATE_TYPES[state] for state, label in policy["states"].items()}
        missing = set()
        states = set()
        teams = connection_nodes(project.get("teams"))
        if not teams:
            raise ValueError("Add a team to the Linear project before setup.")
        for team in teams:
            nodes = connection_nodes(team.get("states"))
            names = [launcher.text_value(node.get("name"), "Linear workflow state") for node in nodes]
            states.update(names)
            for label, expected in required.items():
                if names.count(label) != 1 or not any(node["name"] == label and node.get("type") == expected for node in nodes):
                    missing.add(label)
        validation = self._proof("validation", profile, draft.get("connection_id"), draft["promote_backlog"],
                                 draft.get("inspection"), identity, name, url, workflow_revision,
                                 hashlib.sha256(key.encode()).hexdigest())
        return {"id": identity, "slug": slug, "name": name, "url": url, "states": sorted(states),
                "missing_states": sorted(missing), "valid": not missing, "validation": validation if not missing else None}

    def profile_path(self, identifier):
        profile = {field: value for field, value in self._saved_profile(identifier).items() if field in PROFILE_FIELDS}
        return self._launch_path(profile)

    def _launch_path(self, profile):
        data = encode(profile) + b"\n"
        path = self.launch / (profile["id"] + "-" + hashlib.sha256(data).hexdigest() + ".json")
        try:
            write_file(path, data, create=True)
        except FileExistsError:
            recorded, _ = read_file(path, launcher.MAX_SETTINGS_BYTES, private=True)
            if recorded != data:
                raise ValueError("A saved launch profile changed unexpectedly.")
        return path

    def save(self, draft, repair_ignore=False):
        profile, _, _ = self._draft(draft)
        repository = launcher.physical_path(profile["repository"], "Repository")
        # The provider check may take time. Check the checkout again before any write.
        board = self.validate(draft)
        if not board["valid"] or board["validation"] != draft.get("validation"):
            raise ValueError("Validate the exact project draft and its workflow states again before saving.")
        inspected, raw, ignored = self._inspect(str(repository))
        actual = inspected["draft"]
        if (not isinstance(draft.get("inspection"), str)
                or not hmac.compare_digest(draft["inspection"], actual["inspection"])
                or any(profile[field] != actual[field]
                       for field in ("id", "repository_key", "repository", "origin", "base_branch"))):
            raise ValueError("Repository settings changed. Inspect the checkout again before saving.")
        if raw is not None and not inspected["workflow_error"]:
            launcher.workflow_values(launcher.read_settings_object(raw), profile["repository_key"], board["slug"])
        for saved in self._saved_profiles():
            if saved["id"] == profile["id"]:
                if (saved["repository"] != str(repository) or saved["origin"] != profile["origin"]
                        or saved["repository_key"] != profile["repository_key"]
                        or saved["linear_id"] != board["id"] or saved["linear_project"] != board["slug"]):
                    raise ValueError("This profile belongs to another repository or Linear project.")
            elif saved["linear_id"] == board["id"]:
                raise ValueError("This Linear project already has a saved profile.")
            elif saved["port"] == profile["port"]:
                raise ValueError("Another saved profile already uses this dashboard port.")
        missing = inspected["missing_ignore"]
        if missing and repair_ignore is not True:
            raise ValueError("Approve the listed Git ignore rules before saving.")
        # Reuse the launcher's board pin and project-file writer. This never selects a runner.
        state = self.root.parent / "projects" / profile["id"]
        if state != state.resolve() or state.is_relative_to(repository) or state.is_relative_to(self.source):
            raise ValueError("Keep profile state outside the code and Symphony checkouts, without symlinks.")
        scoped = {**profile, "guidance": profile.get("guidance", []), "state_root": str(state),
                  "tracker_endpoint": self.tracker_endpoint}
        if missing:
            for document in scoped["guidance"]:
                path = repository / document
                entry = launcher.git(repository, "ls-tree", "-z", f"refs/remotes/origin/{profile['base_branch']}",
                                     "--", ":(literal)" + document).stdout
                if path != path.resolve() or not entry.startswith((b"100644 blob ", b"100755 blob ")):
                    raise ValueError(f"Product guidance must be a regular file on the selected base: {document}.")
            common = launcher.git(repository, "rev-parse", "--path-format=absolute", "--git-common-dir").stdout.decode().rstrip("\n")
        else:
            common = launcher.inspect_repository(scoped)
        launcher.bind_state(scoped, common, self.tracker_endpoint, create=False)
        record = {**profile, "connection_id": draft["connection_id"],
                  "linear_id": board["id"], "linear_name": board["name"], "linear_url": board["url"]}
        record_bytes = encode(record) + b"\n"
        if len(record_bytes) > launcher.MAX_SETTINGS_BYTES:
            raise ValueError("The project profile exceeds 64 KiB. Shorten its settings and try again.")
        attempted = []
        try:
            if missing:
                attempted.append(".gitignore")
                self._repair_ignores(repository, ignored, missing)
            if raw is None or inspected["workflow_error"] or draft["promote_backlog"] != actual["promote_backlog"]:
                attempted.append(".ai/workflow.json")
                revision = "missing" if raw is None else hashlib.sha256(raw).hexdigest()
                launcher.save_workflow_settings(scoped, revision, board["slug"], draft["promote_backlog"])
            elif workflow_file(repository) != raw:
                raise ValueError(".ai/workflow.json changed. Inspect the checkout again.")
            path = self._launch_path(profile)
            environment = {"SYMPHONY_STATE_HOME": str(self.root.parent),
                           "SYMPHONY_TEST_LINEAR_ENDPOINT": self.tracker_endpoint}
            launcher.load_profile(path, None, environment, self.source)
            write_file(self._record_path(self.records, record["id"]), record_bytes)
        except (OSError, ValueError) as error:
            message = str(error) if isinstance(error, ValueError) else "Could not finish writing the project profile."
            if attempted:
                message += f" Review {' and '.join(attempted)} before retrying."
            raise ValueError(message) from error
        return {**record, "promote_backlog": draft["promote_backlog"]}

    @staticmethod
    def _repair_ignores(repository, expected, rules):
        def check():
            if ignore_file(repository)[0] != expected:
                raise ValueError(".gitignore changed. Inspect the checkout again before repairing it.")

        current, mode = ignore_file(repository)
        check()
        newline = b"\r\n" if b"\r\n" in (current or b"") else b"\n"
        content = current or b""
        if content and not content.endswith(b"\n"):
            content += newline
        content += b"".join(rule.encode() + newline for rule in rules)
        write_file(repository / ".gitignore", content, mode=mode, create=current is None, check=check)
