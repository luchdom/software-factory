# Logging Best Practices

<!-- Modified for Software Factory. -->

This guide defines logging conventions for Symphony so Codex can diagnose failures quickly.

## Goals

- Make logs searchable by issue and session.
- Capture enough execution context to identify root cause without reruns.
- Keep messages stable so dashboards/alerts are reliable.

## Required Context Fields

When logging issue-related work, include both identifiers:

- `issue_id`: Linear internal UUID (stable foreign key).
- `issue_identifier`: human ticket key (for example `MT-620`).

When logging Codex execution lifecycle events, include:

- `session_id`: combined Codex thread/turn identifier.

## Message Design

- Use explicit `key=value` pairs in message text for high-signal fields.
- Prefer deterministic wording for recurring lifecycle events.
- Include the action outcome (`completed`, `failed`, `retrying`) and the reason/error when available.
- Avoid logging large payloads unless required for debugging.

## Scope Guidance

- `AgentRunner`: log start/completion/failure with issue context, plus `session_id` when known.
- `Orchestrator`: log dispatch, retry, terminal/non-active transitions, and worker exits with issue context. Include `session_id` whenever running-entry data has it.
- `Codex.AppServer`: log session start/completion/error with issue context and `session_id`.

## Operator records

Search for `operator_operation` to trace an operator action through the
browser, Telegram, or local API. The log uses fixed field names for the
environment, build fingerprint, profile or raw runtime, source channel,
action, time, and outcome. The build fingerprint identifies the compiled
operator operation module. Issue, attempt, request, and operation IDs appear
where they are available.

- `status=pending` records acceptance or an active reconciliation.
- `status=applied` records a confirmed result.
- `status=rejected` records an invalid action, stale target, or conflict.
- `status=uncertain` records an operation without independent confirmation.
  Inspect the retained receipt and its `next_action` before retrying.

Search for `operator_api` to identify authentication and request rejection.
These records contain a stable code and omit request headers, payloads, and
target fields. All operator records exclude tokens, pairing links, Workpad
text, answers, notes, local paths, and command output. Read scoped status
and receipts using the
[local operator API guide](../../docs/OPERATOR-DASHBOARD.md#inspect-and-operate-symphony-over-local-http).

## Checklist For New Logs

- Is this event tied to a Linear issue? Include `issue_id` and `issue_identifier`.
- Is this event tied to a Codex session? Include `session_id`.
- Is the failure reason present and concise?
- Is the message format consistent with existing lifecycle logs?
