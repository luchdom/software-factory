"""Assertions for the disposable three-runtime packaged test."""

import hashlib
import json
import re
import threading
import uuid
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path

from critical_protocol import owner_question as project_question
from critical_workflows import PRIVATE_MARKERS, bot_question, request
from run import read_json, write_json
from tracker_fixture import KEEP_LABEL, OWNER_OPERATIONS, all_jobs, issue_uuid, owner_question as workpad_question


def error(response, status, code):
    actual, body = response
    assert actual == status and body["error"]["code"] == code, response


def auth(stock, transit, raw):
    for op, other in ((stock, transit), (raw, stock)):
        error(op.send("/status"), 401, "unauthorized")
        error(op.send("/status", token=other.read_token), 401, "unauthorized")
        error(op.send("/status", token=op.read_token, headers={"Host": "example.invalid"}), 403, "loopback_required")
        operation_id = uuid.uuid4().hex
        body = {"operation_id": operation_id, "scope": op.scope, "action": "pause", "target": {}}
        error(op.send("/operations", body=body, token=op.read_token), 403, "write_required")
        error(op.send("/operations", body={**body, "scope": other.scope}, token=op.write_token), 403, "wrong_scope")
        error(op.send("/operations", body={**body, "action": "answer_question"}, token=op.write_token), 400, "invalid_request")
        error(op.send("/operations/" + operation_id, token=op.read_token), 404, "not_found")
        assert op.status()["intake"]["paused"] is False
    assert len({op.scope for op in (stock, transit, raw)}) == 3
    for op in (stock, transit):
        assert op.status()["profile_id"] == op.runtime.profile["id"]
    assert raw.status()["runtime"]["kind"] == "raw" and raw.status()["profile_id"] is None
    foreign = transit.id("ENG-42")
    error(stock.send("/status?issue_id=" + foreign, token=stock.read_token), 404, "not_found")
    error(raw.send("/status?issue_id=" + stock.id("ENG-42"), token=raw.read_token), 404, "not_found")
    code, state = request(stock.runtime, "/api/v1/state")
    assert code == 200 and {"counts", "generated_at", "running", "retrying", "blocked", "codex_totals", "rate_limits"} <= set(state)
    assert "requests" not in state and "operator" not in state
    error(request(stock.runtime, "/api/v1/state", method="POST"), 405, "method_not_allowed")
    with stock.tracker.lock:
        assert not stock.tracker.effects


def verify_recovery(raw, browser):
    from playwright.sync_api import expect

    issue = raw.id("ENG-80")
    source = raw.runtime.verify_checkout / "check-input.txt"
    state = lambda: raw.status(issue)["verification"][0]
    target = {"issue_id": issue, "revision": raw.revision(issue)}
    recover = {**target, "note": "The fixture host check cleared the blocking condition."}
    raw.action("verify", target, expected="rejected", code="pause_intake_and_stop_active_runs_first")
    raw.action("pause")
    raw.action("verify", target, code="verification_passed")
    passing = state()
    assert passing["status"] == "passed" and len(passing["source_sha256"]) == 64
    source.write_text("fail\n")
    stale = state()
    assert stale["status"] == "stale" and stale["source_sha256"] == passing["source_sha256"]
    raw.action("return_to_todo", recover, expected="rejected")
    assert raw.tracker.states[issue] == "Backlog"
    raw.action("verify", target, expected="rejected", code="verification_failed")
    assert state()["status"] == "failed" and state()["source_sha256"] != passing["source_sha256"]
    source.write_text("pass\n")
    raw.action("verify", target, code="verification_passed")
    assert state()["status"] == "passed" and passing["source_sha256"] == state()["source_sha256"]
    drawer = browser.drawer("ENG-80")
    drawer.get_by_text("private-fixture-check-output", exact=False).wait_for()
    raw.action("return_to_todo", recover)
    assert raw.tracker.states[issue] == "Todo" and raw.status()["intake"]["paused"]
    assert effects(raw, issue) == ["SymphonyOperatorResume"]
    browser_issue = raw.id("ENG-81")
    drawer = browser.drawer("ENG-81")
    drawer.get_by_text("Return to Todo", exact=True).click()
    expect(browser.button("Confirm return to Todo", drawer)).to_be_disabled()
    expect(drawer.get_by_text("A current passed host receipt is required.", exact=True)).to_be_visible()
    browser.button("Run host E2E", drawer).click()
    raw.wait_status(browser_issue, "verification", lambda receipt: receipt["status"] == "passed")
    drawer = browser.drawer("ENG-81")
    drawer.get_by_text("private-fixture-check-output", exact=False).wait_for()
    drawer.get_by_text("Return to Todo", exact=True).click()
    button = browser.button("Confirm return to Todo", drawer)
    expect(button).to_be_enabled()
    note = "The source-bound fixture check passed."
    field = drawer.get_by_label("What changed since the checkpoint?", exact=True)
    confirmed = drawer.get_by_label("I resolved the saved blocker", exact=True)
    field.fill(note)
    confirmed.check()
    expect(field).to_have_value(note)
    expect(confirmed).to_be_checked()
    button.click()
    notice = drawer.locator(f"#factory-recovery-result-{browser_issue}")
    expect(notice).to_have_text("Issue moved to Todo. Intake remains paused.")
    raw.runtime.wait(lambda: raw.tracker.states[browser_issue] == "Todo", "browser guarded return to Todo")
    expect(notice).to_be_visible()
    assert effects(raw, browser_issue) == ["SymphonyOperatorResume"] and raw.status()["intake"]["paused"]
    return {"issue_id": issue, "verification_source_sha256": passing["source_sha256"], "browser_issue_id": browser_issue}


def effects(op, issue):
    with op.tracker.lock:
        return [operation for project, operation, target in op.tracker.effects if project == op.name and target == issue]


def command(attempt, value):
    (attempt / "command").write_text(value + "\n")


def attempt_id(op, issue):
    return op.wait_status(issue, "running", lambda run: run["attempt_id"])["attempt_id"]


def hold_for(op, issue):
    return op.wait_status(issue, "holds", lambda hold: hold["hold_id"])["hold_id"]


def history(op, attempt):
    return read_json(op.runtime.state / "history" / (attempt + ".json"))


def token_totals(op):
    rows = op.metrics()["days"].values()
    return tuple(sum(day[key] or 0 for day in rows) for key in ("input_tokens", "output_tokens"))


def delta(op, baseline):
    return tuple(new - old for new, old in zip(token_totals(op), baseline))


def confirm_specialist(op, attempt, index):
    folder, event = op.worker_event("ENG-44", index, "awaiting_metadata")

    def bound():
        workflow = history(op, attempt).get("workflow") or {}
        return any(agent["id"] == event["child"] and agent["parent_id"] == event["parent"] and agent["role"] == "auditor"
                   for agent in workflow.get("agents", []))

    op.runtime.wait(bound, "metadata-only specialist lookup")
    command(folder, "metadata_bound")


def observe_and_stop(stock, browser):
    baseline = token_totals(stock)
    issue = stock.begin("ENG-44")
    first = attempt_id(stock, issue)
    confirm_specialist(stock, first, 0)
    _, evt = stock.worker_event("ENG-44", 0, "agent_wait")
    started = stock.worker_event("ENG-44", 0, "started")[1]

    def agent_wait():
        workflow = history(stock, first)["workflow"]
        agents = {agent["id"]: agent for agent in workflow["agents"]}
        if workflow["current_occurrence_id"] == evt["revisit"]:
            waiting = agents.get(evt["waiting_child"])
            finished = agents.get(evt["finished_child"])
            if waiting and waiting["status"] == "waiting" and finished and finished["status"] == "completed":
                assert waiting["role"] == finished["role"] == "auditor"
                assert waiting["id"] != finished["id"] and evt["unknown"] not in agents
                assert workflow["waits"][0]["status"] == "open"
                assert workflow["waits"][0]["requester_id"] == waiting["id"]
                return workflow
    observed = stock.runtime.wait(agent_wait, "independent same-role wait and completion")
    assert observed["version"] == 1
    assert "private-fixture-agent-result" not in json.dumps(history(stock, first))
    assert [row["outcome"] for row in observed["occurrences"]] == ["completed", "skipped", None]
    assert len({row["id"] for row in observed["occurrences"]}) == 3
    assert [row["stage_id"] for row in observed["occurrences"]] == ["plan", "audit", "plan"]
    stock.runtime.wait(lambda: delta(stock, baseline) == (117, 13), "duplicate and lower counter rejection")
    browser.go(f"/?session={first}&session_issue=ENG-44")
    roster = browser.page.get_by_role("complementary", name="Session agents")
    roster.get_by_role("button", name="Coordinator Session active").wait_for()
    roster.locator(f'button[phx-value-id="{evt["finished_child"]}"]').get_by_text("Complete", exact=True).wait_for()
    browser.page.get_by_text("Can Product confirm the next step?", exact=True).wait_for()
    if browser.capture:
        browser.screenshot("specialist-wait")
        browser.screenshot("specialist-roster", focus="#factory-roster-title")
        browser.page.locator(f'button[phx-value-id="{evt["waiting_child"]}"]').first.click()
        inspector = browser.page.get_by_role("complementary", name="Session inspector")
        inspector.get_by_text("Auditor", exact=True).first.wait_for()
        browser.screenshot("auditor-inspector", focus="#factory-inspector .inspector-id")

    code, payload = request(stock.runtime, "/api/v1/ENG-44")
    assert code == 200 and payload["issue_id"] == issue and payload["status"] == "running"
    assert payload["workspace"]["path"] == started["workspace"]
    assert "private-fixture-agent-result" not in json.dumps(payload)
    browser.refresh_issue(issue)
    revision = stock.revision(issue)
    paused = stock.action("pause")
    conflicting = {"operation_id": paused["operation_id"], "scope": stock.scope, "action": "resume_intake", "target": {}}
    error(stock.send("/operations", body=conflicting, token=stock.write_token), 409, "operation_conflict")
    assert stock.status(issue)["running"][0]["attempt_id"] == first
    stop = stock.action("stop_attempt", {"issue_id": issue, "attempt_id": first})
    hold = hold_for(stock, issue)
    assert stock.status()["intake"]["paused"] is True and stock.status(issue)["running"] == []
    assert (Path(started["workspace"]) / "stock.py").is_file()
    assert history(stock, first)["workflow"]["occurrences"][-1]["outcome"] is None
    assert stock.metrics()["attempts"][first]["outcome"] == "interrupted"
    requeue = {"issue_id": issue, "revision": revision, "hold_id": hold}
    stock.action("requeue_hold", requeue)
    stock.action("requeue_hold", requeue, expected="rejected", code="stale_target")
    assert stock.status()["intake"]["paused"] and len(stock.attempt_files("ENG-44")) == 1
    browser.go("/")
    browser.button("Resume intake").click()
    next_id = attempt_id(stock, issue)
    assert next_id != first
    confirm_specialist(stock, next_id, 1)
    replacement, _ = stock.worker_event("ENG-44", 1, "agent_wait")
    assert stock.worker_event("ENG-44", 1, "started")[1]["workspace"] == started["workspace"]
    stock.action("stop_attempt", {"issue_id": issue, "attempt_id": first}, expected="rejected", code="stale_target")
    assert stock.status(issue)["running"][0]["attempt_id"] == next_id
    command(replacement, "finish")
    stock.runtime.wait(lambda: history(stock, next_id)["status"] == "completed", "replacement finish")
    saved = history(stock, next_id)["workflow"]
    assert saved["waits"][0]["status"] == "resolved" and saved["occurrences"][-1]["outcome"] is None
    assert [agent["status"] for agent in saved["agents"] if agent["role"] == "auditor"] == ["completed", "completed"]
    stock.runtime.wait(lambda: delta(stock, baseline) == (234, 26), "same workload on a distinct counter scope")
    check_redacted_log(stock, stop["operation_id"], issue, first)
    return {"issue_id": issue, "initial_attempt": first, "replacement_attempt": next_id, "initial_hold": hold}


def race(submit, send):
    from playwright.sync_api import expect

    go = threading.Event()
    result = []
    page = submit.page
    binding = "fixtureSubmit" + uuid.uuid4().hex
    expect(submit).to_be_enabled()
    page.expose_function(binding, go.set)
    submit.evaluate("""(button, binding) => {
        button.form.addEventListener("submit", () => {
            window[binding]().then(() => { document.documentElement.dataset.fixtureSubmit = binding });
        }, {once: true, capture: true});
    }""", binding)

    def send_update():
        if go.wait(timeout=20):
            result.append(send())

    thread = threading.Thread(target=send_update, daemon=True)
    thread.start()
    submit.click()
    page.wait_for_function("binding => document.documentElement.dataset.fixtureSubmit === binding", arg=binding)
    thread.join(timeout=3)
    assert len(result) == 1, "The browser submit did not start the Telegram side of the race"
    return result[0]


def consume(op, update):
    op.runtime.wait(lambda: op.telegram.consumed(op.name, update), "Telegram update consumed")


def request_ready(op, issue, status):
    return op.wait_status(issue, "requests", lambda item: item["kind"] != "legacy" and item["status"] == status)


def answer_hash(answer):
    return hashlib.sha256(json.dumps(answer, ensure_ascii=False, sort_keys=True).encode()).hexdigest()


def live_numbered(op, browser):
    from playwright.sync_api import expect

    issue = op.begin("ENG-45")
    attempt = attempt_id(op, issue)
    opened = request_ready(op, issue, "open")
    browser.refresh_issue(issue)
    question = project_question("ENG-45", "numbered")
    offered = bot_question(op, question, numbered=True)
    wrong, _ = op.telegram.callback(op.name, offered, "Option 1", chat_id=999000)
    consume(op, wrong)
    assert not request_ready(op, issue, "open")["receipt_saved"]
    submit = browser.enter_answer("ENG-45", scene="numbered-request")
    browser.reload()
    expect(browser.page.get_by_role("dialog", name="Owner request").get_by_role("radio").first).to_be_checked()
    assert not request_ready(op, issue, "open")["receipt_saved"]
    update, _ = race(submit, lambda: op.telegram.callback(op.name, offered, "Option 2"))
    consume(op, update)
    folder, receipt = op.worker_event("ENG-45", 0, "receipt")
    answer = {"browser": "1", "telegram": "2"}[receipt["source"]]
    assert receipt["answer_sha256"] == answer_hash(answer)
    saved = request_ready(op, issue, "answer_saved")
    assert saved["receipt_saved"] and not saved["queue_allowed"] and saved["request_id"] == opened["request_id"]
    code, payload = request(op.runtime, "/api/v1/ENG-45")
    assert code == 200 and question not in json.dumps(payload)
    assert question not in json.dumps(op.status(issue))
    if browser.capture:
        browser.view_saved_answer("ENG-45").get_by_text("Answer saved · Waiting for worker", exact=True).wait_for()
        browser.screenshot("answer-saved-unacknowledged", require_dialog=True)
    command(folder, "ack")
    assert op.worker_event("ENG-45", 0, "acknowledged")[1]["receipt_id"] == receipt["receipt_id"]
    acknowledged = request_ready(op, issue, "acknowledged")
    assert acknowledged["attempt_id"] == attempt
    op.runtime.wait(lambda: history(op, attempt)["status"] == "completed", "live owner request completion")
    assert not effects(op, issue)
    return {"issue_id": issue, "attempt_id": attempt, "request_id": saved["request_id"], "receipt_id": receipt["receipt_id"],
            "source": receipt["source"]}


def automatic_verification(op, browser):
    from playwright.sync_api import expect

    identifier = "ENG-51"
    trace = op.runtime.root / "host-invocations.jsonl"
    assert not trace.exists()
    issue = op.begin(identifier)
    attempt = attempt_id(op, issue)
    folder, blocked = op.worker_event(identifier, 0, "host_blocked")
    opened = request_ready(op, issue, "open")
    assert opened["attempt_id"] == attempt
    assert [json.loads(line)["step"] for line in trace.read_text().splitlines()] == ["prepare"]
    browser.go(f"/?session={attempt}&session_issue={identifier}&stage=qa")
    panel = browser.page.locator("#factory-inspector .factory-verification-progress")
    expect(panel).to_contain_text("Blocked")
    expect(panel).to_contain_text("Prepare the stock tests")
    assert panel.get_attribute("data-occurrence") == blocked["occurrence"]
    bot_question(op, "Is the host ready to retry automatic verification?", numbered=True)
    browser.refresh_issue(issue)
    (op.runtime.root / "host-prerequisite-ready").touch()
    browser.enter_answer(identifier).click()
    receipt = op.worker_event(identifier, 0, "receipt")[1]
    assert receipt["source"] == "browser" and receipt["answer_sha256"] == answer_hash("1")
    command(folder, "ack")
    verified = op.worker_event(identifier, 0, "host_verified")[1]
    assert verified["occurrence"] == blocked["occurrence"]
    invocations = [json.loads(line) for line in trace.read_text().splitlines()]
    assert [entry["step"] for entry in invocations] == ["prepare", "prepare", "check"]
    assert invocations[1]["workspace"] == invocations[2]["workspace"]
    assert len({entry["head"] for entry in invocations}) == 1
    op.runtime.wait(lambda: history(op, attempt)["status"] == "completed", "automatic verification handoff")
    occurrences = history(op, attempt)["workflow"]["occurrences"]
    qa, acceptance = occurrences
    assert qa["id"] == verified["occurrence"] and qa["outcome"] == "completed"
    assert acceptance["id"] == verified["acceptance_id"] and acceptance["outcome"] == "failed"
    reason = "The acceptance check found a different location after switching."
    action = "Correct the selection and rerun the location check."
    browser.go(f"/?session={attempt}&session_issue={identifier}&stage=evaluate")
    browser.reload()
    for selector in ("#factory-stage-problem", "#factory-inspector .factory-stage-explanation"):
        expect(browser.page.locator(selector)).to_contain_text(reason)
        expect(browser.page.locator(selector)).to_contain_text(action)
    browser.page.locator("#factory-inspector").get_by_role("link", name="Open saved work").click()
    drawer = browser.page.get_by_role("dialog", name="Issue details")
    evidence = drawer.get_by_role("region", name="Saved work and evidence")
    expect(evidence).to_be_visible()
    expect(evidence).to_be_focused()
    assert not effects(op, issue)
    return {"issue_id": issue, "attempt_id": attempt, "occurrence_id": qa["id"],
            "receipt_id": receipt["receipt_id"], "steps": [entry["step"] for entry in invocations]}


def held_written(op, browser):
    from playwright.sync_api import expect

    issue = op.begin("ENG-46")
    first = attempt_id(op, issue)
    opened = request_ready(op, issue, "open")
    folder, _ = op.worker_event("ENG-46", 0, "owner_ask")
    command(folder, "eof")
    held = request_ready(op, issue, "held")
    assert held["hold_id"] != opened["hold_id"] and not held["receipt_saved"] and not held["queue_allowed"]
    op.no_dispatch("ENG-46", 1)
    op.reset()
    assert request_ready(op, issue, "held")["hold_id"] == held["hold_id"]
    op.no_dispatch("ENG-46", 1)
    question = project_question("ENG-46", "written")
    offered = bot_question(op, question)
    browser_text = "Private fixture written browser reply ✓"
    telegram_text = "Private fixture written Telegram reply ✓"
    wrong = op.telegram.message(op.name, telegram_text, reply_to=offered["message_id"] + 1000)
    consume(op, wrong)
    wrong = op.telegram.message(op.name, telegram_text, reply_to=offered["message_id"], chat_id=999000)
    consume(op, wrong)
    assert not request_ready(op, issue, "held")["receipt_saved"]
    button = browser.enter_answer("ENG-46", written=browser_text, scene="written-request-held")
    browser.reload()
    expect(browser.page.get_by_label("Your answer", exact=True)).to_have_value(browser_text)
    assert not request_ready(op, issue, "held")["receipt_saved"]
    update = race(button, lambda: op.telegram.message(op.name, telegram_text, reply_to=offered["message_id"]))
    consume(op, update)
    saved = request_ready(op, issue, "answer_saved")
    assert saved["queue_allowed"] and saved["request_id"] == held["request_id"]
    browser.view_saved_answer("ENG-46")
    browser.page.wait_for_function(
        "draft => !Object.values(sessionStorage).some(value => value.includes(draft))",
        arg=browser_text,
    )
    raw_status = json.dumps(op.status(issue))
    assert question not in raw_status and browser_text not in raw_status and telegram_text not in raw_status
    if browser.capture:
        browser.view_saved_answer("ENG-46").get_by_text("Answer saved · Waiting for next run", exact=True).wait_for()
        browser.screenshot("held-answer-saved", require_dialog=True)

    op.no_dispatch("ENG-46", 1)
    workspace = Path(op.worker_event("ENG-46", 0, "started")[1]["workspace"])
    moved = workspace.with_name(workspace.name + "-moved")
    workspace.rename(moved)
    try:
        browser.queue_saved_answer("ENG-46")
        browser.page.get_by_text("The current hold could not be queued", exact=False).wait_for()
        assert request_ready(op, issue, "answer_saved")["hold_id"] == saved["hold_id"]
        op.no_dispatch("ENG-46", 1)
    finally:
        moved.rename(workspace)
    browser.queue_saved_answer("ENG-46")
    successor = attempt_id(op, issue)
    assert successor != first
    path, receipt = op.worker_event("ENG-46", 1, "receipt")
    answer = {"browser": browser_text, "telegram": telegram_text}[receipt["source"]]
    assert receipt["answer_sha256"] == answer_hash(answer)
    handle = op.worker_event("ENG-46", 1, "successor")[1]["handle"]
    (op.runtime.root / "foreign-handle").write_text(handle)
    command(path, "eof")
    next_hold = op.wait_status(issue, "requests", lambda item: item["queue_allowed"] and item["hold_id"] != saved["hold_id"])
    assert next_hold["request_id"] == saved["request_id"] and next_hold["receipt_saved"]
    stale = {"issue_id": issue, "revision": op.revision(issue), "hold_id": saved["hold_id"]}
    op.action("requeue_hold", stale, expected="rejected")
    op.no_dispatch("ENG-46", 2)

    baseline = token_totals(op)
    other = op.begin("ENG-48")
    op.worker_event("ENG-48", 0, "fresh_counter")
    op.wait_status(other, "holds", lambda item: item["kind"] == "awaiting_review")
    op.runtime.wait(lambda: delta(op, baseline) == (27, 3), "unrelated work records its own counter")
    assert op.worker_event("ENG-48", 0, "started")[1]["handle_in_prompt"] is False
    op.no_dispatch("ENG-46", 2)
    browser.queue_saved_answer("ENG-46")
    successor2 = attempt_id(op, issue)
    assert successor2 not in (first, successor)
    path2, reread = op.worker_event("ENG-46", 2, "receipt")
    assert reread == receipt, "The successor must read the original immutable answer"
    command(path2, "ack")
    assert op.worker_event("ENG-46", 2, "acknowledged")[1]["receipt_id"] == receipt["receipt_id"]
    assert request_ready(op, issue, "acknowledged")["attempt_id"] == successor2
    if browser.capture:
        browser.view_saved_answer("ENG-46").get_by_text("Reply received", exact=True).wait_for()
        browser.screenshot("held-answer-acknowledged", require_dialog=True)
    assert not effects(op, issue)
    return {"issue_id": issue, "request_id": saved["request_id"], "source_attempt": first,
            "lost_successor_attempt": successor, "acknowledging_attempt": successor2,
            "source": receipt["source"], "receipt_id": receipt["receipt_id"]}


def lost_workers(op, browser):
    from playwright.sync_api import expect

    results = []
    for identifier, after_save in [("ENG-49", None), ("ENG-47", True), ("ENG-50", False)]:
        hard_exit = after_save is None
        if identifier == "ENG-47":
            op.runtime.env["SYMPHONY_TEST_TURN_TIMEOUT_MS"] = "18000"
            op.reset()
        issue = op.begin(identifier)
        attempt = attempt_id(op, issue)
        opened = request_ready(op, issue, "open")
        op.worker_event(identifier, 0, "owner_ask")
        if hard_exit:
            op.runtime.crash()
            op.runtime.start()
            op.ready()
        elif after_save:
            question = bot_question(op, project_question(identifier, "written"))
            reply = "Private fixture reply before timeout"
            update = op.telegram.message(op.name, reply, reply_to=question["message_id"])
            consume(op, update)
            _, receipt = op.worker_event(identifier, 0, "receipt")
            assert receipt["source"] == "telegram" and receipt["answer_sha256"] == answer_hash(reply)
        else:
            fresh = browser.request_dialog(identifier, "Answer question")
            expect(fresh.get_by_label("Your answer", exact=True)).to_have_value("")
        if after_save:
            held = op.wait_status(issue, "requests", lambda item: item["queue_allowed"])
        else:
            held = request_ready(op, issue, "held")
        assert opened["request_id"] == held["request_id"] and opened["hold_id"] != held["hold_id"]
        assert held["receipt_saved"] == (after_save is True)
        op.no_dispatch(identifier, 1)
        op.reset()
        assert request_ready(op, issue, "answer_saved" if after_save else "held")["hold_id"] == held["hold_id"]
        op.no_dispatch(identifier, 1)
        metric = op.metrics()["attempts"][attempt]
        if hard_exit:
            assert metric["outcome"] == "interrupted" and metric["finished_at"] is None
        else:
            assert metric["outcome"] == "failed" and metric["finished_at"] is not None
        results.append({"issue_id": issue, "attempt_id": attempt, "request_id": held["request_id"], "hold_id": held["hold_id"],
                        "receipt_saved": held["receipt_saved"], "finish_time_known": metric["finished_at"] is not None})
    return results


def latest_legacy_operation(op, issue):
    return op.wait_status(issue, "owner_receipts", lambda row: row["operation_id"])["operation_id"]


def provider_receipt(op, issue):
    state = op.tracker.issue(op.project, issue)
    _, receipt = state["comments"]["nodes"]
    evidence = re.search(r"```symphony-owner-answer\n(.*)\n```", receipt["body"])
    assert evidence is not None, "Missing immutable provider receipt"
    return receipt["id"], json.loads(evidence[1])


def workpad_failures(op, browser, inspector):
    if not op.status()["intake"]["paused"]:
        op.action("pause")
    results = []
    jobs = [job for job in all_jobs(op.project) if job.get("drop")]
    offered_after = 0
    rotated_offer = None
    for index, job in enumerate(jobs):
        issue = issue_uuid(op.project, job)
        identifier = job["identifier"]
        operation = job["drop"]
        dropped = op.tracker.arm_drop(issue, operation)
        question = workpad_question(job)
        offer = bot_question(op, question, after=offered_after, numbered=True)
        if index % 2:
            update, callback = op.telegram.callback(op.name, offer, "Option 2")
            consume(op, update)
            assert op.telegram.callback_result(op.name, callback) == "Checking this checkpoint…", identifier
        else:
            browser.enter_answer(identifier).click()
            update = None
        assert dropped.wait(22), (f"Provider never committed {operation} for {op.name}/{identifier}",
                                  op.tracker.errors[-4:])
        original = latest_legacy_operation(op, issue)
        uncertain = op.operation(original)
        assert uncertain["status"] == "uncertain", uncertain
        position = OWNER_OPERATIONS.index(operation)
        expected = list(OWNER_OPERATIONS[:position + 1])
        assert effects(op, issue) == expected
        receipt_id, receipt = provider_receipt(op, issue)
        channel, choice = ("paired Telegram operator", "2") if update else ("local browser operator", "1")
        assert receipt["source"] == channel and receipt["answer"] == choice

        # Close the connected page so its reconnect reload cannot race the next navigation.
        browser.fresh_page()
        op.runtime.stop()
        offered_after = op.telegram.latest_message_id(op.name)
        if job["human_edit"]:
            edited = op.tracker.human_edit(op.project, issue, "Keep the newest human note after the provider write.")
        op.tracker.restore_reads(issue)
        op.runtime.start()
        assert op.ready()["intake"]["paused"]
        assert effects(op, issue) == expected, "A restart repeated a provider effect without fresh authorization"
        if index == 0:
            probe = {"operation_id": uuid.uuid4().hex, "scope": op.scope, "action": "reconcile_owner_receipt",
                     "target": {"original_operation_id": original}}
            error(op.send("/operations", body=probe, token=op.read_token), 403, "write_required")
            error(inspector.send("/operations", body=probe, token=inspector.write_token), 403, "wrong_scope")
            error(inspector.send("/operations/" + original, token=inspector.read_token), 404, "not_found")
        if index == 2:
            next_job = jobs[index + 1]
            next_issue = issue_uuid(op.project, next_job)
            rotated_offer = bot_question(op, workpad_question(next_job), after=offered_after, numbered=True)
            offered_after = op.telegram.latest_message_id(op.name)
            browser.pair(connected=True)
            for old_offer in (offer, rotated_offer):
                stale, callback = op.telegram.callback(op.name, old_offer, "Option 1")
                consume(op, stale)
                assert "Expired" in op.telegram.callback_result(op.name, callback)
            assert effects(op, issue) == expected
            assert effects(op, next_issue) == [], "A revoked pairing wrote to the next pending Workpad"
        with op.tracker.lock:
            cut = len(op.tracker.requests)
        recovery = op.action("reconcile_owner_receipt", {"original_operation_id": original},
                             expected="rejected" if job["human_edit"] else "applied",
                             code="owner_receipt_conflict" if job["human_edit"] else "owner_receipt_queued")
        post = op.tracker.issue(op.project, issue)
        assert post["labels"]["nodes"] == [KEEP_LABEL]
        if job["human_edit"]:
            assert effects(op, issue) == expected
            assert post["comments"]["nodes"][0] == edited and post["state"]["name"] == "Backlog"
        else:
            assert effects(op, issue) == list(OWNER_OPERATIONS)
            assert post["state"]["name"] == "Todo" and "Decision status: resolved" in post["comments"]["nodes"][0]["body"]
            assert op.operation(original)["code"] == "owner_receipt_queued"
        assert provider_receipt(op, issue) == (receipt_id, receipt)
        with op.tracker.lock:
            confirmations = op.tracker.requests[cut:]
            assert (op.name, "SymphonyOwnerDecisionIssue", (issue,)) in confirmations
            assert (op.name, "SymphonyOwnerDecisionReceipt", (receipt_id,)) in confirmations
        assert question not in json.dumps(op.status(issue))
        check_redacted_log(op, recovery["operation_id"], original_id=original)
        results.append({"issue_id": issue, "operation_id": original, "provider_receipt_id": receipt_id,
                        "dropped_response": operation, "source": channel, "reconciliation": recovery["code"]})
        if index == 3:
            assert offer["message_id"] > rotated_offer["message_id"]
            results[-1]["pairing_rotation"] = {"expired_message_id": rotated_offer["message_id"],
                                              "accepted_message_id": offer["message_id"]}

    job = next(job for job in all_jobs(op.project) if job.get("race"))
    issue = issue_uuid(op.project, job)
    offered = bot_question(op, workpad_question(job), after=offered_after, numbered=True)
    button = browser.enter_answer(job["identifier"])
    update, _ = race(button, lambda: op.telegram.callback(op.name, offered, "Option 2"))
    consume(op, update)
    original = latest_legacy_operation(op, issue)
    op.runtime.wait(lambda: op.operation(original)["code"] == "owner_receipt_queued", "single queued Workpad answer")
    receipt_id, receipt = provider_receipt(op, issue)
    assert {"local browser operator": "1", "paired Telegram operator": "2"}[receipt["source"]] == receipt["answer"]
    assert op.tracker.states[issue] == "Todo" and effects(op, issue) == list(OWNER_OPERATIONS)
    results.append({"issue_id": issue, "operation_id": original, "provider_receipt_id": receipt_id, "source": receipt["source"]})
    return results


def check_redacted_log(op, operation_id, issue=None, attempt=None, original_id=None):
    def find():
        paths = (op.runtime.state.parent / "logs").rglob("symphony.log*")
        lines = [line for path in paths if path.is_file() for line in path.read_text(errors="replace").splitlines()]
        for value in [op.read_token, op.write_token, op.telegram.token(op.name), *PRIVATE_MARKERS,
                      "Private fixture reply", "Private fixture written", "Which receipt should", "Which calculation should"]:
            assert all(value not in line for line in lines), "Sensitive fixture content reached runtime logs"
        return next((line for line in lines if "operator_operation" in line and f"operation_id={operation_id} " in line and
                     ("status=applied" in line or "status=rejected" in line)), None)
    line = op.runtime.wait(find, f"redacted structured operation log for {operation_id}", timeout=15)
    assert "source=api " in line and re.search(r"\bbuild_revision=[a-f0-9]+ ", line)
    for field, value in [("issue_id", issue), ("attempt_id", attempt), ("original_operation_id", original_id)]:
        if value:
            assert field + "=" + value in line


def analytics(stock, transit, raw, stock_browser, transit_browser, raw_browser):
    from playwright.sync_api import expect

    stock_browser.go("/analytics")
    metric_path = stock.runtime.state / "project-metrics.json"
    backup = metric_path.with_suffix(".fixture-backup")
    metric_path.rename(backup)
    metric_path.mkdir()
    baseline = read_json(backup)["days"]
    coverage = stock.status()["metrics"]["coverage_through"]
    try:
        stock.runtime.wait(lambda: stock.status()["metrics"]["health"] == "degraded", "metrics write failure")
        health = stock.status()["metrics"]
        assert health["code"] == "write_failed" and health["coverage_through"] == coverage
        stock_browser.page.get_by_text("Metrics collection interrupted", exact=False).wait_for()
        assert read_json(backup)["days"] == baseline
    finally:
        metric_path.rmdir()
        backup.rename(metric_path)
    stock.runtime.wait(lambda: stock.status()["metrics"]["health"] == "ok", "metrics writer recovery")
    stable = token_totals(stock)
    stock_browser.fresh_page()
    stock.reset()
    assert token_totals(stock) == stable
    status_before = stock.status()
    stock_browser.go("/factory", absolute=True)
    stock_browser.page.get_by_role("heading", name="Real-time workflow view", exact=True).wait_for()
    stock_browser.go("/legacy", absolute=True)
    stock_browser.page.locator("#runtime-diagnostics").wait_for(state="attached")
    stock_browser.go("/")
    status_after = stock.status()
    for key in ("scope", "intake", "holds", "requests", "owner_receipts"):
        assert status_after[key] == status_before[key]
    assert token_totals(stock) == stable
    stock_browser.go("/analytics")
    table = stock_browser.page.get_by_role("table")
    expect(table.get_by_role("row")).to_have_count(8)
    table.get_by_text("Partial", exact=True).first.wait_for()
    table.get_by_text("No data collected", exact=True).first.wait_for()
    stock_browser.page.get_by_role("heading", name="Finish time unknown", exact=True).wait_for()
    stock_browser.page.get_by_label("Analytics period", exact=True).select_option("14")
    expect(table.get_by_role("row")).to_have_count(15)
    snapshot = stock.metrics()
    dated_attempts = Counter(
        (datetime.fromtimestamp(attempt["finished_at"] / 1_000_000, timezone.utc).date().isoformat(), attempt["outcome"])
        for attempt in snapshot["attempts"].values() if attempt["finished_at"] is not None
    )
    for day_index, day in snapshot["days"].items():
        if day["input_tokens"] is not None:
            date = datetime.fromtimestamp(int(day_index) * 86_400, timezone.utc).date().isoformat()
            row = table.get_by_role("row", name=re.compile(r"^" + re.escape(date)))
            expected = [day["input_tokens"], day["output_tokens"]]
            expected += [dated_attempts[(date, result)] for result in ("completed", "failed", "interrupted")]
            actual = row.get_by_role("cell").all_text_contents()[1:]
            assert actual == [str(value) for value in expected], (date, actual, expected)
    [fallback] = [run for path in (transit.runtime.state / "history").glob("*.json")
                  if (run := read_json(path))["issue_identifier"] == "ENG-42"]
    assert fallback["workflow"]["coordinator_id"] and fallback["workflow"]["version"] is None
    assert fallback["workflow"]["agents"] == [] and fallback["workflow"]["stages"] == []
    stock_browser.go("/agents")
    stock_browser.page.get_by_role("heading", name="Agent directory", exact=True).wait_for()
    stock_browser.go("/events")
    stock_browser.page.get_by_role("heading", name="Event log", exact=True, level=1).wait_for()
    transit_browser.go(f"/?session={fallback['id']}&session_issue=ENG-42")
    transit_browser.page.get_by_text("Workflow stages unreported", exact=True).wait_for()
    transit_browser.page.get_by_role("button", name="Coordinator Recorded").wait_for()
    raw_browser.go("/analytics")
    raw_browser.page.get_by_role("heading", name="Daily history unavailable", exact=True).wait_for()
    assert raw.status()["metrics"]["health"] == "unavailable"
    assert transit.status()["metrics"]["health"] == "ok"
    assert token_totals(transit) == (0, 0)
    return {"recorded_tokens": stable, "days": [7, 14], "failed_write_recovered": True}


def board_controls(raw, browser):
    from playwright.sync_api import expect

    if not raw.status()["intake"]["paused"]:
        raw.action("pause")
    browser.go("/factory/board")
    page = browser.page
    backlog = page.get_by_role("region", name="Backlog", exact=True)
    blocked = page.get_by_role("region", name="Blocked", exact=True)
    waiting = blocked.locator(".board-card").filter(has_text="ENG-84")
    expect(blocked.get_by_text("Waiting for a dependency in Linear", exact=True)).to_be_visible()
    expect(waiting.get_by_text("Linear · Backlog", exact=True)).to_be_visible()
    expect(blocked.get_by_role("button", name="Move to Todo", exact=False)).to_have_count(0)
    issue = raw.id("ENG-82")
    browser.screenshot("board-actions", focus=f"[phx-value-id='{issue}'][phx-click='move_board_issue']")
    choice = blocked.get_by_role("button", name="Review decision · ENG-84", exact=True)
    choice.focus()
    page.keyboard.press("Enter")
    dialog = page.get_by_role("dialog").filter(has_text=workpad_question(raw.tracker.jobs[raw.id("ENG-84")]))
    expect(dialog.get_by_text("Recommended", exact=True)).to_be_visible()
    expect(dialog.get_by_text("Record the existing behavior for a later change.", exact=True)).to_be_visible()
    browser.screenshot("board-decision", require_dialog=True)
    page.keyboard.press("Escape")
    expect(dialog).not_to_be_visible()
    expect(choice).to_be_focused()

    move = backlog.get_by_role("button", name="Move to Todo · ENG-82", exact=True)
    move.focus()
    page.keyboard.press("Enter")
    expect(page.locator("#factory-board-move-result")).to_have_text("ENG-82 · Moved to Todo in Linear.")
    expect(page.get_by_role("region", name="Todo", exact=True).get_by_text("ENG-82", exact=True)).to_be_visible()
    assert effects(raw, issue) == ["SymphonyBoardMoveToTodo"]
    assert raw.tracker.states[issue] == "Todo" and raw.status()["intake"]["paused"]
    assert not raw.attempt_files("ENG-82")
    return {"moved": 1, "writes": 1, "worker_starts": 0, "blocked_lane": True, "decision_options": 2}


def check_critical_cases(operators, browsers):
    stock, transit, raw = operators
    stock_browser, transit_browser, raw_browser = browsers
    auth(stock, transit, raw)
    isolation = transit.status()
    assert isolation["running"] == [] and isolation["owner_receipts"] == []
    for op, browser in ((stock, stock_browser), (raw, raw_browser)):
        browser.pair(practice=True)
    cases = {}
    for name, check, args in [
        ("verification", verify_recovery, (raw, raw_browser)),
        ("running_workflow", observe_and_stop, (stock, stock_browser)),
        ("live_numbered", live_numbered, (stock, stock_browser)),
        ("automatic_verification", automatic_verification, (stock, stock_browser)),
        ("held_written", held_written, (stock, stock_browser)),
        ("worker_losses", lost_workers, (stock, stock_browser)),
        ("profile_workpad", workpad_failures, (stock, stock_browser, transit)),
        ("raw_workpad", workpad_failures, (raw, raw_browser, transit)),
        ("analytics", analytics, (*operators, *browsers)),
        ("board_controls", board_controls, (raw, raw_browser)),
    ]:
        cases[name] = check(*args)
        write_json(stock.runtime.root / "verified-cases.json", cases)
        final = transit.status()
        for key in ("scope", "profile_id", "issues", "intake", "holds", "running", "requests", "owner_receipts", "verification"):
            assert final[key] == isolation[key], f"{name} changed the Transit project field {key}"
    for op in (stock, raw):
        for receipt in op.codes:
            error(transit.send("/operations/" + receipt["operation_id"], token=transit.read_token), 404, "not_found")
    assert not [op for op in stock.tracker.effects if op[0] == "transit"]
    return cases
