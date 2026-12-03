"""Scripted Codex 0.169.0 exchanges for the packaged workflow fixture."""

import hashlib
import json
import os
import queue
import re
import sys
import threading
import time
import uuid
from pathlib import Path


def emit(value):
    print(json.dumps(value), flush=True)


def turn_value(turn_id, status):
    return {"id": turn_id, "status": status, "items": []}


def thread_value(thread_id, *, parent=None, role=None):
    now = int(time.time())
    source = "appServer"
    if parent is not None:
        source = {"subAgent": {"thread_spawn": {"parent_thread_id": parent, "agent_role": role, "depth": 1}}}
    return {"id": thread_id, "sessionId": parent or thread_id, "parentThreadId": parent, "projectId": None,
            "createdAt": now, "updatedAt": now, "cwd": str(Path.cwd()), "ephemeral": False,
            "cliVersion": "0.169.0", "preview": "", "modelProvider": "openai", "source": source,
            "agentRole": role, "status": {"type": "active", "activeFlags": []}, "turns": []}


def owner_question(identifier, kind):
    return f"Which receipt should {identifier} use?" if kind == "numbered" else f"What should {identifier} record?"


class Protocol:
    def __init__(self):
        self.inbox = queue.Queue()
        self.responses = {}
        self.metadata = {}
        self.seq = 4200
        threading.Thread(target=self.listen, daemon=True).start()

    def listen(self):
        for line in sys.stdin:
            self.inbox.put(json.loads(line))
        self.inbox.put(None)

    def await_message(self, timeout=None):
        try:
            message = self.inbox.get(timeout=timeout)
        except queue.Empty:
            return {}
        if message is None:
            raise SystemExit(0)
        return message

    def service(self):
        message = self.await_message(0.05)
        if not message:
            return
        if message.get("method") == "thread/read":
            params = message["params"]
            assert params.get("includeTurns", False) is False and params["threadId"] in self.metadata
            emit({"id": message["id"], "result": {"thread": self.metadata[params["threadId"]]}})
        elif message.get("method") == "turn/interrupt":
            emit({"id": message["id"], "result": {}})
        else:
            assert "method" not in message and "id" in message, message.get("method")
            self.responses[message["id"]] = message["result"]


class Turn:
    def __init__(self, protocol, project, job, thread_id, turn_id, prompt, fixture_root):
        self.protocol = protocol
        self.job = job
        self.thread_id = thread_id
        self.turn_id = turn_id
        parent = fixture_root / "worker-runs" / project["id"] / job["identifier"]
        parent.mkdir(parents=True, exist_ok=True)
        self.earlier = sorted(parent.iterdir(), key=lambda path: path.stat().st_mtime_ns)
        self.directory = parent / thread_id
        self.directory.mkdir()
        self.handle = re.search(r"Call `answer_read`\s+with handle `([^`]+)`", prompt)
        self.trace("started", workspace=str(Path.cwd()), thread_id=thread_id, turn_id=turn_id, pid=os.getpid(),
                   handle_in_prompt=bool(self.handle))

    def trace(self, event, **fields):
        with (self.directory / "events.jsonl").open("a") as stream:
            stream.write(json.dumps({"event": event, **fields}) + "\n")

    def command(self):
        path = self.directory / "command"
        action = path.read_text().strip() if path.is_file() else ""
        if action == "eof":
            self.trace("fixture_eof")
            os._exit(17)
        return action

    def wait_command(self, expected):
        while self.command() != expected:
            self.protocol.service()

    def notify(self, method, **params):
        emit({"method": method, "params": params})

    def call(self, arguments, *, call_id=None, thread_id=None, turn_id=None, defer=False, succeeds=True):
        self.protocol.seq += 1
        rpc_id = self.protocol.seq
        emit({"id": rpc_id, "method": "item/tool/call",
              "params": {"threadId": thread_id or self.thread_id, "turnId": turn_id or self.turn_id,
                         "callId": call_id or str(uuid.uuid4()), "tool": "symphony_report", "arguments": arguments}})
        return rpc_id if defer else self.result(rpc_id, succeeds)

    def result(self, rpc_id, succeeds=True):
        while rpc_id not in self.protocol.responses:
            self.command()
            self.protocol.service()
        result = self.protocol.responses.pop(rpc_id)
        assert result["success"] is succeeds, f"Unexpected dynamic tool outcome for RPC {rpc_id}"
        if succeeds:
            payload = result["contentItems"][0]
            assert payload["type"] == "inputText"
            return json.loads(payload["text"])
        return None

    def usage(self, thread_id, input_tokens, output_tokens, *, turn=None):
        def totals(i, o):
            return {"inputTokens": i, "outputTokens": o, "cachedInputTokens": min(i, 4),
                    "reasoningOutputTokens": min(o, 3), "totalTokens": i + o}
        self.notify("thread/tokenUsage/updated", threadId=thread_id, turnId=turn or self.turn_id,
                    tokenUsage={"total": totals(input_tokens, output_tokens), "last": totals(1, 1),
                                "modelContextWindow": 100_000})

    def owner(self, kind):
        if self.handle:
            self.successor()
            return
        assert not self.earlier, "An unresolved request was redispatched without a bound successor"
        occ = self.call({"type": "stage_enter", "stage": "plan"})["occurrence_id"]
        args = {"type": "owner_ask", "occurrence_id": occ, "kind": kind,
                "question": owner_question(self.job["identifier"], kind)}
        if kind == "numbered":
            args.update(options=[
                {"number": 1, "label": "Use the saved plan", "description": "Keep the plan from this run."},
                {"number": 2, "label": "Update the plan", "description": "Review the scope before work starts."},
            ], recommendation=1)
        pending = self.call(args, defer=True)
        # A usage event after the deferred call tests continued servicing of the port.
        self.usage(self.thread_id, 7, 3)
        self.trace("owner_ask", occurrence_id=occ)
        receipt = self.result(pending)
        self.ack(receipt)
        self.call({"type": "stage_finish", "occurrence_id": occ, "outcome": "completed"})

    def successor(self):
        assert self.earlier, "A fresh request must start without a recovery handle"
        handle = self.handle[1]
        # Save only opaque handle evidence. An unrelated protocol job tries this real handle.
        self.trace("successor", handle=handle)
        self.call({"type": "answer_read", "handle": "invalid-" + handle}, succeeds=False)
        self.call({"type": "answer_read", "handle": handle}, thread_id=self.earlier[0].name, succeeds=False)
        receipt = self.call({"type": "answer_read", "handle": handle})
        self.ack(receipt)

    def ack(self, receipt):
        identity = receipt["receipt"]["id"]
        answer = json.dumps(receipt["receipt"]["answer"], ensure_ascii=False, sort_keys=True).encode()
        self.trace("receipt", receipt_id=identity, answer_sha256=hashlib.sha256(answer).hexdigest(),
                   source=receipt["receipt"]["source"])
        self.wait_command("ack")
        args = {"type": "answer_ack", "handle": receipt["handle"], "receipt_id": identity}
        self.call({**args, "receipt_id": "wrong-" + identity}, succeeds=False)
        prior = self.call(args)
        assert self.call(args) == prior
        self.trace("acknowledged", receipt_id=identity)

    def workflow(self):
        assert not self.handle, "An unrelated run received an owner-request handle"
        self.usage(self.thread_id, 90, 10)
        self.usage(self.thread_id, 90, 10)
        self.usage(self.thread_id, 9, 1)
        self.usage(self.thread_id, 27, 3)
        self.usage(self.thread_id, 990, 10, turn="retired-turn")
        first = self.call({"type": "stage_enter", "stage": "plan"})["occurrence_id"]
        if self.earlier:
            previous = [json.loads(line) for line in (self.earlier[0] / "events.jsonl").read_text().splitlines()]
            retired = next(event for event in previous if event["event"] == "agent_wait")
            self.call({"type": "stage_finish", "occurrence_id": retired["revisit"], "outcome": "completed"}, succeeds=False)
            self.notify("thread/status/changed", threadId=retired["waiting_child"], status={"type": "idle"})
            self.usage(self.earlier[0].name, 900, 100)
        self.call({"type": "stage_enter", "stage": "audit"}, succeeds=False)
        finish = {"type": "stage_finish", "occurrence_id": first, "outcome": "completed"}
        call_id = str(uuid.uuid4())
        result = self.call(finish, call_id=call_id)
        assert self.call(finish, call_id=call_id) == result
        self.call({**finish, "outcome": "failed"}, call_id=call_id, succeeds=False)
        self.call({"type": "stage_enter", "stage": "unknown-stage"}, succeeds=False)
        second = self.call({"type": "stage_enter", "stage": "audit"})["occurrence_id"]
        self.call({"type": "stage_finish", "occurrence_id": second, "outcome": "skipped"})
        revisit = self.call({"type": "stage_enter", "stage": "plan"})["occurrence_id"]
        assert len({first, second, revisit}) == 3
        self.call({"type": "stage_finish", "occurrence_id": revisit, "outcome": "completed"},
                  turn_id="retired-turn", succeeds=False)

        children = [str(uuid.uuid4()) for _ in range(4)]
        auditor1, auditor2, pm, unknown = children
        for child, role in [(auditor1, "auditor"), (auditor2, "auditor"), (pm, "product-manager")]:
            metadata = thread_value(child, parent=self.thread_id, role=role)
            self.protocol.metadata[child] = metadata
            if child != auditor2:
                self.notify("thread/started", thread=metadata)
        self.usage(auditor2, 890, 110, turn="unbound-child-turn")
        self.specialist_activity(auditor2, "started")
        foreign = thread_value(unknown, parent="unknown-parent", role="auditor")
        self.notify("thread/started", thread=foreign)
        self.usage(unknown, 900, 100)
        self.trace("awaiting_metadata", child=auditor2, parent=self.thread_id)
        self.wait_command("metadata_bound")
        wait = self.call({"type": "wait_open", "occurrence_id": revisit, "requester_id": auditor1,
                          "responder_id": pm, "question": "Can Product confirm the next step?"})
        self.usage(auditor1, 18, 2, turn="child-turn-1")
        self.usage(auditor2, 9, 1, turn="child-turn-2")
        self.specialist_activity(auditor2, "completed")
        self.collaboration("wait", {pm: {"status": "running", "message": "private-fixture-agent-result"}})
        self.notify("thread/status/changed", threadId=auditor1,
                    status={"type": "active", "activeFlags": ["waitingOnUserInput"]})
        self.trace("agent_wait", first=first, skipped=second, revisit=revisit,
                   waiting_child=auditor1, finished_child=auditor2, unknown=unknown)
        self.wait_command("finish")
        self.call({"type": "wait_close", "occurrence_id": revisit, "request_id": wait["request_id"],
                   "revision": wait["revision"], "outcome": "resolved"})
        self.collaboration("wait", {auditor1: {"status": "completed"}})
        # Close the attempt with its revisited stage still open.
        self.trace("returning")

    def collaboration(self, tool, states):
        self.notify("item/completed", threadId=self.thread_id, turnId=self.turn_id,
                    completedAtMs=int(time.time() * 1000),
                    item={"type": "collabAgentToolCall", "id": str(uuid.uuid4()), "tool": tool,
                          "status": "completed", "senderThreadId": self.thread_id, "receiverThreadIds": list(states),
                          "agentsStates": states})

    def specialist_activity(self, thread_id, kind):
        self.notify("item/completed", threadId=self.thread_id, turnId=self.turn_id,
                    completedAtMs=int(time.time() * 1000),
                    item={"type": "subAgentActivity", "id": str(uuid.uuid4()), "kind": kind,
                          "agentThreadId": thread_id, "agentPath": "/root/audit",
                          "model": None, "reasoningEffort": None})

    def complete_counter(self):
        assert not self.handle, "An unrelated run received an owner-request handle"
        foreign_handle = self.directory.parents[2].with_name("foreign-handle")
        self.call({"type": "answer_read", "handle": foreign_handle.read_text().strip()}, succeeds=False)
        self.usage(self.thread_id, 9, 1)
        self.usage(self.thread_id, 27, 3)
        self.trace("fresh_counter")

    def automatic_verification(self):
        enter = {"type": "stage_enter", "stage": "qa"}
        self.call({**enter, "argv": ["anything"]}, succeeds=False)
        reply = self.call(enter)
        occurrence = reply["occurrence_id"]
        blocked = reply["verification"]
        assert blocked["status"] == "blocked" and blocked["reason"] and blocked["next_action"]
        complete = {"type": "stage_finish", "occurrence_id": occurrence, "outcome": "completed"}
        self.call(complete, succeeds=False)
        self.call({"type": "verification_retry", "occurrence_id": occurrence}, succeeds=False)
        self.trace("host_blocked", occurrence=occurrence)
        question = {
            "type": "owner_ask", "occurrence_id": occurrence, "kind": "numbered",
            "question": "Can the host retry the stock tests now?",
            "options": [
                {"number": 1, "label": "Retry the checks", "description": "The required toolchain is ready."},
                {"number": 2, "label": "Keep the issue on hold", "description": "The toolchain still needs attention."},
            ],
            "recommendation": 1,
        }
        receipt = self.call(question)
        self.ack(receipt)
        checked = self.call({"type": "verification_retry", "occurrence_id": occurrence})
        assert checked["verification"]["status"] == "passed"
        self.call(complete)
        result = self.call({"type": "stage_enter", "stage": "evaluate"})
        assert "verification" not in result
        self.call({"type": "stage_finish", "occurrence_id": result["occurrence_id"], "outcome": "failed",
                   "reason": "The acceptance check found a different location after switching.",
                   "next_action": "Correct the selection and rerun the location check."})
        self.trace("host_verified", occurrence=occurrence, acceptance_id=result["occurrence_id"])
