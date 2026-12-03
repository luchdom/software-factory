"""Local app-server fixture for the backlog review protocol."""

import json
import sys


def send(message):
    print(json.dumps(message), flush=True)


def tool_call(request_id, tool, arguments):
    send({
        "id": request_id,
        "method": "item/tool/call",
        "params": {"threadId": "queue", "tool": tool, "arguments": arguments},
    })


trace_path, staff_role = sys.argv[1:]
with open(trace_path, "w", encoding="utf-8", buffering=1) as trace:
    for line in sys.stdin:
        trace.write(line)
        request = json.loads(line)
        method = request.get("method")
        if method == "initialize":
            result = {}
        elif method == "config/read":
            result = {"config": {}}
        elif method == "mcpServerStatus/list":
            result = {"data": [], "nextCursor": None}
        elif method == "thread/start":
            result = {"thread": {"id": "queue"}}
        elif method == "turn/start":
            send({"id": request["id"], "result": {"turn": {"id": "review"}}})
            agents = {"pm": {"status": "completed"}, "staff": {"status": "completed"}, "idle": {"status": "running"}}
            send({"method": "item/completed", "params": {
                "threadId": "queue", "item": {"type": "collabAgentToolCall", "agentsStates": agents},
            }})
            tool_call(100, "unavailable_tool", {})
            tool_call(101, "queue_review_result", {
                "decision": "nominate", "issue_id": "one", "reason": "Dependencies are complete.",
                "pm_review": "Fits the milestone.", "staff_review": "Ready to build.",
            })
            continue
        elif request.get("id") == 101 and "result" in request:
            send({"method": "turn/completed", "params": {"threadId": "queue", "turn": {"id": "review"}}})
            continue
        elif method == "thread/read":
            child = request["params"]["threadId"]
            role = {"pm": "product-manager", "staff": staff_role}[child]
            result = {"thread": {"id": child, "source": {"subAgent": {"thread_spawn": {
                "parent_thread_id": "queue", "agent_role": role,
            }}}}}
        else:
            continue
        send({"id": request["id"], "result": result})
