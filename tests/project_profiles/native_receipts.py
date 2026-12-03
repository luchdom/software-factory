"""Create native-review protocol records only under the disposable fixture home."""
from datetime import datetime, timezone
import json
from pathlib import Path
import sqlite3
import uuid


def reviews_for_turn(turn, root):
    home = root / "codex-home"
    assert home.is_dir() and (root / "fixture-projects.json").is_file()
    folder = home / "sessions"
    folder.mkdir(exist_ok=True)
    def record(db, thread, role, events):
        file = folder / f"rollout-fixture-{thread}.jsonl"
        rows = [{"timestamp": datetime.now(timezone.utc).isoformat(), "type": kind, "payload": data}
                for kind, data in events]
        file.write_text("".join(json.dumps(row) + "\n" for row in rows))
        db.execute("INSERT INTO threads VALUES (?,?,?)", (thread, str(file), role))

    with sqlite3.connect(home / "state_5.sqlite") as db:
        db.execute("CREATE TABLE IF NOT EXISTS threads(id TEXT PRIMARY KEY,rollout_path TEXT,agent_role TEXT)")
        db.execute("CREATE TABLE IF NOT EXISTS thread_spawn_edges(parent_thread_id TEXT,child_thread_id TEXT)")
        record(db, turn.thread_id, None, [("session_meta", {"id": turn.thread_id, "cwd": str(Path.cwd())})])
        for stage, role in [("qa", "qa"), ("review", "staff-engineer"), ("evaluate", "product-manager")]:
            result = turn.call({"type": "stage_enter", "stage": stage})
            if stage == "qa":
                assert result["verification"]["status"] == "passed", result["verification"]
                source = result["verification"]["source_sha256"]
            occurrence = result["occurrence_id"]
            child, child_turn = str(uuid.uuid4()), str(uuid.uuid4())
            marker = f'SYMPHONY_APPROVED {turn.job["identifier"]} {occurrence} {source}'
            meta = {"id": child, "cwd": str(Path.cwd()), "agent_role": role,
                    "source": {"subagent": {"thread_spawn": {"parent_thread_id": turn.thread_id, "agent_role": role}}}}
            record(db, child, role, [("session_meta", meta), ("event_msg", {"type": "task_started", "turn_id": child_turn}),
                   ("event_msg", {"type": "task_complete", "turn_id": child_turn, "last_agent_message": marker})])
            db.execute("INSERT INTO thread_spawn_edges VALUES (?,?)", (turn.thread_id, child))
            turn.call({"type": "stage_finish", "occurrence_id": occurrence, "outcome": "completed"})
    occurrence = turn.call({"type": "stage_enter", "stage": "handoff"})["occurrence_id"]
    turn.call({"type": "stage_finish", "occurrence_id": occurrence, "outcome": "completed"})
