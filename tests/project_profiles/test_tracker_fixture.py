"""Guards and fault behavior of the disposable tracker server."""

import json
import unittest
import uuid

from tracker_fixture import DropResponse, OWNER_OPERATIONS, Tracker, issue_uuid, owner_question

RECEIPT = "query SymphonyOwnerDecisionReceipt { comments(filter: {id: {eq: $id}}) { nodes { id } } }"
CREATE = "mutation SymphonyOwnerDecisionRecord { commentCreate(input: {id: $id, issueId: $issue, body: $body}) { success } }"


class TrackerFixtureTest(unittest.TestCase):
    def test_default_disallows_writes_and_foreign_reads(self):
        with Tracker("guards") as tracker:
            stock, transit = tracker.projects
            path = "/stockroom/graphql"
            key = "symphony-local-fixture"
            with self.assertRaisesRegex(AssertionError, "reads"):
                tracker.respond(path, key, {"query": CREATE, "variables": {}})
            with self.assertRaisesRegex(AssertionError, "credentials"):
                tracker.respond(path, "not-the-fixture-token", {})
            foreign = issue_uuid(transit, transit["jobs"][0])
            with self.assertRaisesRegex(AssertionError, "another project's issue"):
                tracker.respond(path, key, {
                    "query": "query SymphonyReviewedIssue { issue(id: $id) { project { slugId } } }",
                    "variables": {"id": foreign},
                })
            self.assertNotEqual(stock["linear_project"], transit["linear_project"])

    def test_dropped_response_preserves_committed_provider_receipt(self):
        with Tracker("drop", critical=True) as tracker:
            project = tracker.projects[0]
            job = next(job for job in project["extra"] if job.get("drop") == OWNER_OPERATIONS[0])
            issue_id = issue_uuid(project, job)
            receipt_id = str(uuid.uuid4())
            key = "symphony-local-fixture"
            event = tracker.arm_drop(issue_id, OWNER_OPERATIONS[0])
            creation = {"query": CREATE, "variables": {"id": receipt_id, "issue": issue_id,
                        "body": f"## Owner answer\n{owner_question(job)}\n```symphony-owner-answer\n{json.dumps({})}\n```"}}
            with self.assertRaises(DropResponse):
                tracker.respond("/stockroom/graphql", key, creation)
            self.assertTrue(event.is_set())
            read = {"query": RECEIPT, "variables": {"id": receipt_id}}
            self.assertIn("errors", tracker.respond("/stockroom/graphql", key, read))
            tracker.restore_reads(issue_id)
            result = tracker.respond("/stockroom/graphql", key, read)
            self.assertEqual(result["data"]["comments"]["nodes"][0]["id"], receipt_id)
            with self.assertRaisesRegex(AssertionError, "Foreign receipt read"):
                tracker.respond("/transit/graphql", key, read)
            with self.assertRaisesRegex(AssertionError, "Duplicate provider effect"):
                tracker.respond("/stockroom/graphql", key, creation)
            self.assertEqual(len(tracker.effects), 1)
