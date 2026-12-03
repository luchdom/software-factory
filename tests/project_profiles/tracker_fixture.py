"""Disposable project boards and a scoped loopback Linear GraphQL fixture."""

import copy
import hashlib
import json
import re
import socket
import threading
import uuid
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def task(identifier, title, module, broken, fixed, cases, *, requires_host=False):
    return dict(identifier=identifier, title=title, module=module, broken=broken,
                fixed=fixed, cases=cases, requires_host=requires_host)


PROJECTS = [
    {
        "id": "stockroom", "name": "Stockroom", "linear_project": "a13be771cc01",
        "jobs": [task("ENG-42", "Calculate missing stock", "stock",
                      "def order(minimum, on_hand):\n    return 0\n",
                      "def order(minimum, on_hand):\n    return max(0, minimum - on_hand)\n",
                      ["order(10, 4) == 6", "order(3, 7) == 0"])],
    },
    {
        "id": "transit", "name": "Metropolitan Transit Operations and Passenger Information",
        "linear_project": "0b5017c11f12",
        "jobs": [
            task("ENG-42", "Wrap arrivals across midnight", "arrivals",
                 "def arrival(departure, travel):\n    return departure + travel\n",
                 "def arrival(departure, travel):\n    return (departure + travel) % 1440\n",
                 ["arrival(1435, 15) == 10", "arrival(120, 30) == 150"]),
            task("SAAS-90043", "Calculate group fares", "fares",
                 "def fare(count, unit):\n    return unit\n",
                 "def fare(count, unit):\n    return count * unit\n",
                 ["fare(3, 200) == 600", "fare(0, 200) == 0"], requires_host=True),
        ],
    },
]

OWNER_OPERATIONS = (
    "SymphonyOwnerDecisionRecord",
    "SymphonyOwnerDecisionLabels",
    "SymphonyOwnerDecisionResolve",
    "SymphonyOwnerDecisionQueue",
)
KEEP_LABEL = {"id": "fixture-ordinary", "name": "keep-this-label"}
DECISION_LABEL = {"id": "fixture-decision", "name": "needs-decision"}
CHOICES = [
    {"id": "1", "label": "Use the direct calculation", "description": "Keep the calculation in this module."},
    {"id": "2", "label": "Defer the calculation", "description": "Record the existing behavior for a later change."},
]
EMPTY_PAGE = {"hasNextPage": False, "endCursor": None}
STATE_TYPES = {"Backlog": "backlog", "Todo": "unstarted", "In Progress": "started", "Blocked": "started", "Done": "completed"}


def all_jobs(project):
    return project["jobs"] + ([project["stoppable"]] if "stoppable" in project else []) + project.get("extra", [])


def issue_uuid(project, job):
    return str(uuid.uuid5(uuid.NAMESPACE_URL, f"symphony-fixture/{project['id']}/{job['identifier']}"))


def owner_question(job):
    return f"Which calculation should we use for {job['identifier']}?"


def workpad_for(job):
    if job.get("workpad_decision"):
        decision = {"id": f"reply-{job['identifier'].lower()}", "question": owner_question(job),
                    "options": CHOICES, "recommended": "1"}
        return ("## Symphony Workpad\n\nStage: Waiting for owner\nDecision status: waiting for owner\n\n"
                f"```symphony-decision\n{json.dumps(decision)}\n```\n")
    if job["requires_host"]:
        return ("## Symphony Workpad\n\nStage: Blocked on host check\n\n"
                "### Durable capability blocker\nMachPortRendezvousServer requires host verification.\n")
    return "## Symphony Workpad\n\nStage: Local implementation\n"


def critical_projects():
    stock, transit = copy.deepcopy(PROJECTS)
    prefix = stock["jobs"][0]
    stock["extra"] = [
        {**prefix, "identifier": f"ENG-{number}", "title": title, "protocol": protocol, "initial": "Backlog"}
        for number, title, protocol in [
            (44, "Report verified workflow observations", "workflow"),
            (45, "Answer a numbered project request", "numbered"),
            (46, "Recover the written request after worker exit", "written"),
            (47, "Recover the timed out project request", "written"),
            (48, "Verify separate eligible stock work", "complete"),
            (49, "Recover the interrupted project runtime", "written"),
            (50, "Recover a timeout before the answer is saved", "written"),
            (51, "Verify the stock change on the trusted host", "automatic"),
        ]
    ]
    transit["protocol_capable"] = False
    raw = {"id": "legacy", "name": "Raw legacy fixture", "linear_project": "", "jobs": [], "extra": []}
    raw["verification"] = {**prefix, "identifier": "ENG-80", "title": "Recover a source-bound host check",
                           "requires_host": True, "initial": "Backlog"}
    raw["extra"].append(raw["verification"])
    raw["extra"].append({**raw["verification"], "identifier": "ENG-81", "title": "Confirm the host check from the dashboard"})
    raw["extra"].extend([
        {**prefix, "identifier": "ENG-82", "title": "Queue a ready issue from its card",
         "initial": "Backlog", "manual_board_move": True},
        {**prefix, "identifier": "ENG-83", "title": "Waiting for a dependency in Linear", "initial": "Blocked"},
        {**prefix, "identifier": "ENG-84", "title": "Review an open board decision",
         "initial": "Backlog", "workpad_decision": True},
    ])
    for project in (stock, raw):
        for number, operation in enumerate((*OWNER_OPERATIONS, OWNER_OPERATIONS[2], None), 60):
            project["extra"].append({
                **prefix, "identifier": f"ENG-{number}", "title": f"Owner decision {number}",
                "initial": "Backlog", "workpad_decision": True, "drop": operation,
                "human_edit": number == 64, "race": number == 65,
            })
    return [stock, transit, raw]


def linear_issue(project, job, state, base_url):
    stamp = "2026-01-15T10:00:00Z"
    issue_id = issue_uuid(project, job)
    empty = {"nodes": [], "pageInfo": EMPTY_PAGE}
    labels = [KEEP_LABEL, DECISION_LABEL] if job.get("workpad_decision") else []
    return {
        "id": issue_id, "identifier": job["identifier"], "title": job["title"],
        "description": job.get("description", f"Correct {job['module']}.py and run its product check."),
        "state": state_value(project, state),
        "project": {"id": project["linear_project"] + "-project", "slugId": project["linear_project"]}, "priority": 1,
        "url": f"{base_url}/issues/{job['identifier']}",
        "labels": {"nodes": copy.deepcopy(labels), "pageInfo": EMPTY_PAGE},
        "inverseRelations": empty, "assignee": None,
        "createdAt": stamp, "updatedAt": stamp, "archivedAt": None,
        "team": {"id": project["linear_project"] + "-team",
                 "states": {"nodes": [state_value(project, name) for name in STATE_TYPES], "pageInfo": EMPTY_PAGE}},
        "projectMilestone": {"id": project["id"], "name": project["name"] + " pilot", "sortOrder": 1},
        "comments": {"nodes": [{"id": f"note-{issue_id}", "body": workpad_for(job), "updatedAt": stamp}],
                     "pageInfo": EMPTY_PAGE},
    }


def state_value(project, name):
    return {"id": f"{project['linear_project']}:{name}", "name": name, "type": STATE_TYPES[name]}


class DropResponse(Exception):
    """The tracker committed a write and disconnected before replying."""


class Tracker(ThreadingHTTPServer):
    def __init__(self, namespace, include_stoppable=False, *, critical=False):
        super().__init__(("127.0.0.1", 0), Handler)
        self.critical = critical
        self.projects = [{**p, "profile_id": f"{p['id']}-{namespace}",
                          "linear_project": hashlib.sha256(f"{namespace}/{p['id']}".encode()).hexdigest()[:12]}
                         for p in (critical_projects() if critical else copy.deepcopy(PROJECTS))]
        if include_stoppable:
            transit = self.projects[1]
            transit["stoppable"] = {**transit["jobs"][0], "identifier": "ENG-44", "stoppable": True,
                                    "title": "Recheck the transit timetable"}
        self.lock = threading.Lock()
        self.states = {issue_uuid(p, j): j.get("initial", "Backlog" if j.get("stoppable") else "Todo")
                       for p in self.projects for j in all_jobs(p)}
        self.jobs = {issue_uuid(p, j): j for p in self.projects for j in all_jobs(p)}
        self.issues = {}
        for project in self.projects:
            base_url = self.endpoint(project).removesuffix("/graphql")
            jobs = {issue_uuid(project, job): job for job in all_jobs(project)}
            self.issues[project["id"]] = {
                uid: linear_issue(project, job, self.states[uid], base_url) for uid, job in jobs.items()
            }
        self.receipts = {p["id"]: {} for p in self.projects}
        self.requests = []
        self.errors = []
        self.effects = []
        self.faults = {}
        self.frozen = {}
        self.start_after_next_queue_read = None
        self.revision = datetime(2026, 1, 15, 10, tzinfo=timezone.utc)

    def endpoint(self, project):
        return f"http://127.0.0.1:{self.server_port}/{project['id']}/graphql"

    def arm_drop(self, issue_id, operation):
        assert self.critical and (operation in OWNER_OPERATIONS) and self.jobs[issue_id].get("workpad_decision")
        with self.lock:
            assert issue_id not in self.faults and issue_id not in self.frozen
            event = threading.Event()
            self.faults[issue_id] = (operation, event)
            return event

    def restore_reads(self, issue_id):
        with self.lock:
            self.frozen.pop(issue_id)

    def issue(self, project, issue_id):
        with self.lock:
            issue = copy.deepcopy(self.issues[project["id"]][issue_id])
            issue["state"] = state_value(project, self.states[issue_id])
            return issue

    def human_edit(self, project, issue_id, text):
        assert self.critical
        with self.lock:
            issue = self.issues[project["id"]][issue_id]
            workpad = issue["comments"]["nodes"][0]
            workpad["body"] += f"\n### Human note\n{text}\n"
            workpad["updatedAt"] = issue["updatedAt"] = self.next_revision()
            return copy.deepcopy(workpad)

    def next_revision(self):
        self.revision += timedelta(seconds=1)
        return self.revision.isoformat().replace("+00:00", "Z")

    def authorize(self, path, authorization):
        project = next((p for p in self.projects if path == f"/{p['id']}/graphql"), None)
        assert project, "Unexpected tracker fixture endpoint"
        expected = "symphony-local-fixture-legacy" if project["id"] == "legacy" else "symphony-local-fixture"
        assert authorization == expected, "Unexpected tracker fixture credentials"
        return project

    def respond(self, path, authorization, payload):
        project = self.authorize(path, authorization)
        assert "query" in payload and "variables" in payload
        variables = payload["variables"]
        query = payload["query"]
        name = re.match(r"\s*(query|mutation)\s+(\w+)", query)
        assert name, "Expected a named tracker operation"
        kind, operation = name.groups()
        assert payload.get("operationName", operation) == operation, "Mismatched explicit operation"
        if kind == "mutation":
            assert self.critical, "The standard fixture permits only project reads"
            return self.mutate(project, operation, variables, query)
        assert "mutation " not in query, "Mixed tracker operations are forbidden"
        if operation == "SymphonyWorkflowProject":
            assert set(variables) == {"projectSlug"} and "project(id: $projectSlug)" in query
            slug = variables["projectSlug"]
            self.requests.append((project["id"], operation, (slug,)))
            return {"data": {"project": {"slugId": slug} if slug == project["linear_project"] else None}}
        if operation == "SymphonyOwnerDecisionReceipt":
            return self.fetch_receipt(project, variables, query)
        if operation in {"SymphonyReviewedIssue", "SymphonyOperatorIssue", "SymphonyOwnerDecisionIssue", "SymphonyBoardMoveIssue"}:
            assert (self.critical or operation == "SymphonyReviewedIssue") and set(variables) == {"id"}
            assert "issue(id: $id)" in query and re.search(r"\bproject\s*\{\s*(?:id\s+)?slugId\b", query)
            issue_id = variables["id"]
            issue = self.issues[project["id"]].get(issue_id)
            assert issue is not None or issue_id not in self.jobs, "Read targets another project's issue"
            if issue_id in self.frozen:
                return {"errors": [{"message": "Fixture paused independent confirmation"}]}
            self.requests.append((project["id"], operation, (issue_id,)))
            return {"data": {"issue": issue and {**issue, "state": state_value(project, self.states[issue_id])}}}
        slug = variables.get("projectSlug")
        assert slug == project["linear_project"], f"Unscoped {operation} or another board"
        assert "slugId" in query and "$projectSlug" in query
        allowed = {"SymphonyLinearPoll", "SymphonyCoordinatorQueue", "SymphonyOperatorBoard", "SymphonyLinearIssuesById"}
        assert operation in allowed, f"Unknown operation {operation}"
        expected_keys = {
            "SymphonyLinearPoll": {"projectSlug", "stateNames", "first", "relationFirst", "after"},
            "SymphonyCoordinatorQueue": {"projectSlug", "stateNames", "first", "relationFirst", "after"},
            "SymphonyOperatorBoard": {"projectSlug", "after"},
            "SymphonyLinearIssuesById": {"ids", "projectSlug", "first", "relationFirst"},
        }
        assert set(variables) == expected_keys[operation], f"Unexpected variables for {operation}"
        nodes = [{**issue, "state": state_value(project, self.states[uid])}
                 for uid, issue in self.issues[project["id"]].items()]
        if operation == "SymphonyCoordinatorQueue":
            assert 'type: {eq: "started"}' in query and "pageInfo { hasNextPage }" in query
            nodes = [n for n in nodes if n["state"]["name"] in variables["stateNames"] or n["state"]["type"] == "started"]
            if self.start_after_next_queue_read:
                self.states[self.start_after_next_queue_read] = "In Progress"
                self.start_after_next_queue_read = None
        elif operation == "SymphonyLinearPoll":
            nodes = [node for node in nodes if node["state"]["name"] in variables["stateNames"]]
        if operation == "SymphonyLinearIssuesById":
            assert set(variables["ids"]).issubset({node["id"] for node in nodes}), "Refreshed another project's issue"
            nodes = [node for node in nodes if node["id"] in variables["ids"]]
        self.requests.append((project["id"], operation, tuple(n["id"] for n in nodes)))
        return {"data": {"issues": {"nodes": nodes, "pageInfo": EMPTY_PAGE}}}

    def fetch_receipt(self, project, variables, query):
        assert self.critical and set(variables) == {"id"} and "id: {eq: $id}" in query
        receipt_id = variables["id"]
        assert str(uuid.UUID(receipt_id)) == receipt_id
        receipt = self.receipts[project["id"]].get(receipt_id)
        assert receipt or not any(receipt_id in receipts for receipts in self.receipts.values()), "Foreign receipt read"
        if receipt and receipt["issue"]["id"] in self.frozen:
            return {"errors": [{"message": "Fixture paused receipt confirmation"}]}
        self.requests.append((project["id"], "SymphonyOwnerDecisionReceipt", (receipt_id,)))
        return {"data": {"comments": {"nodes": [receipt] if receipt else [], "pageInfo": EMPTY_PAGE}}}

    def mutate(self, project, operation, variables, query):
        issues = self.issues[project["id"]]
        target = variables["id"]
        if operation == "SymphonyOwnerDecisionRecord":
            assert set(variables) == {"id", "issue", "body"} and "issueId: $issue" in query
            assert str(uuid.UUID(target)) == target
            issue_id = variables["issue"]
            operation_field = "commentCreate"
        elif operation == "SymphonyOwnerDecisionResolve":
            assert set(variables) == {"id", "body"} and "commentUpdate(id: $id" in query and target.startswith("note-")
            issue_id = target.removeprefix("note-")
            operation_field = "commentUpdate"
        else:
            assert operation in {*OWNER_OPERATIONS, "SymphonyOperatorResume", "SymphonyBoardMoveToTodo"}, f"Unexpected mutation {operation}"
            assert "issueUpdate(id: $id" in query
            issue_id = target
            operation_field = "issueUpdate"
        assert issue_id in issues, "Mutation targets another project's issue"
        assert issue_id not in self.frozen, "Mutation attempted before independent confirmation recovered"
        issue = issues[issue_id]
        job = self.jobs[issue_id]
        key = (project["id"], operation, issue_id)
        self.requests.append((project["id"], operation, (issue_id,)))
        # Record attempted duplicate writes so the runner can assert that reconciliation never reissues one.
        assert key not in self.effects, f"Duplicate provider effect {operation} for {issue_id}"
        assert self.states[issue_id] == "Backlog"
        stamp = self.next_revision()
        if operation == "SymphonyOwnerDecisionRecord":
            body = variables["body"]
            assert job.get("workpad_decision") and body.startswith("## Owner answer") and owner_question(job) in body
            assert "```symphony-owner-answer\n" in body
            assert all(target not in receipts for receipts in self.receipts.values()), "Receipt identity already used"
            receipt = {"id": target, "body": body, "issue": {"id": issue_id}, "updatedAt": stamp}
            self.receipts[project["id"]][target] = receipt
            issue["comments"]["nodes"].append(receipt)
        elif operation == "SymphonyOwnerDecisionResolve":
            assert job.get("workpad_decision")
            checkpoint = issue["comments"]["nodes"][0]
            assert checkpoint["id"] == target and checkpoint["body"] in variables["body"]
            assert "Decision status: resolved" in variables["body"]
            checkpoint.update(body=variables["body"], updatedAt=stamp)
        elif operation == "SymphonyOwnerDecisionLabels":
            assert job.get("workpad_decision") and set(variables) == {"id", "labels"} and "labelIds: $labels" in query
            assert variables["labels"] == [KEEP_LABEL["id"]], "Unrelated labels must be preserved"
            issue["labels"]["nodes"] = [KEEP_LABEL.copy()]
        else:
            assert set(variables) == {"id", "state"} and variables["state"] == state_value(project, "Todo")["id"]
            allowed = {"SymphonyOwnerDecisionQueue": "workpad_decision",
                       "SymphonyOperatorResume": "requires_host",
                       "SymphonyBoardMoveToTodo": "manual_board_move"}[operation]
            assert job.get(allowed), "The fixture issue does not permit this state change"
            self.states[issue_id] = "Todo"
        issue["updatedAt"] = stamp
        self.effects.append(key)
        drop = self.faults.get(issue_id)
        if drop and drop[0] == operation:
            _, event = self.faults.pop(issue_id)
            self.frozen[issue_id] = operation
            event.set()
            raise DropResponse
        return {"data": {operation_field: {"success": True}}}


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):  # noqa: N802 (stdlib HTTP callback)
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        with self.server.lock:
            try:
                result = json.dumps(self.server.respond(self.path, self.headers.get("Authorization"), payload)).encode()
            except DropResponse:
                self.close_connection = True
                self.connection.shutdown(socket.SHUT_RDWR)
                return
            except (AssertionError, KeyError, ValueError) as error:
                self.server.errors.append(str(error))
                result = json.dumps({"errors": [{"message": str(error)}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(result)))
        self.end_headers()
        self.wfile.write(result)

    def log_message(self, _format, *_args):
        pass
