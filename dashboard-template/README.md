# Software Factory dashboard template

Open [index.html](index.html) in a browser to replay a fictional inventory delivery
session. The example opens at the readiness audit. The first **Next event**
shows the Auditor waiting for the Product manager. The next shows the Product
manager asking you for a decision. Select a numbered step or an agent in the
side panel to inspect its work. **Follow session** returns the inspector to
the reported specialist. **Activity log** shows the selected agent's events
through the replay position. **Plan** shows sample steps and recorded decisions.
Runtime diagnostics and recent activity sit beneath the map. Token charts and
delivery pace are available from **Analytics**.

The replay runs offline with plain HTML, CSS, JavaScript and CSS portraits. The intake button previews pausing and resuming new work. The
settings gear opens General, Telegram and Runtime. Telegram previews
notifications and masks sample bot keys. The form sends and saves no credentials.

## Shared dashboard styles

The Phoenix dashboard and the standalone replay use the same
[workflow stylesheet](factory.css) and [issue drawer stylesheet](issue-drawer.css).
The [style guide](../docs/DASHBOARD-STYLE-GUIDE.md#software-factory-dashboard)
links to the component catalogue and describes how to verify both views.

## Issue details

Select a Board card to open its issue drawer. The top shows the milestone,
priority, assigned agent and saved checkpoint. **Session history** lets you
choose a saved run and inspect its timestamped events. Dependencies, host E2E
receipts, instructions, saved changes and the workpad belong to that issue.

- [Warehouse routing](http://127.0.0.1:4173/?issue=INV-248#board) uses the
  same example session as the Workflow view. The replay waits while you inspect
  the running issue. Confirming **Stop current run**
  pauses example intake, holds the issue and adds the run to its history.
  **Resume intake** allows new work while the issue stays held.
  **Restart replay** in Workflow starts the example again.
- [Sign-in checkpoint](http://127.0.0.1:4173/?issue=DEMO-180#board) has a
  placeholder issue link, an issue dependency, a sample browser receipt and a
  saved patch. Its example evidence is local to the template.

The Board uses sample records in either source mode. Live mode hides the
example stop action. Closing a drawer returns focus to its opener. Reloading
the page resets the demonstration.

## Workflow definition and decisions

The `workflow_reporting` section of the shared workflow defines the nine stages
and twelve roles. The project launcher reads this definition for the live
dashboard. Each run keeps the definition it started with. The offline replay
uses a generated copy. **Workflow definition → View definition as JSON** shows
the stage IDs, labels and participating roles. [Shared workflow](../workflows/WORKFLOW.md) ·
[Generated replay definition](workflow.js)

After editing the shared definition, run
`python3 -B scripts/generate_dashboard_workflow.py` from the repository root.
Run the same command with `--check` to verify the offline copy matches.

[data.js](data.js) supplies the example session events and pending requests.
A request identifies its stage, requester, intended respondent and question.
The audit can remain in the same step while the next reply changes hands.

| Example | What happens |
| --- | --- |
| [Auditor waiting on PM](http://127.0.0.1:4173/?example=agent-wait) | The Auditor waits while Product prepares a recommendation. Open **View request** to read their question. |
| [Waiting on your decision](http://127.0.0.1:4173/?example=your-input) | **Review decision** shows three numbered choices, their consequences and one recommendation. Choosing an option records that exact answer. |
| [Waiting on a written answer](http://127.0.0.1:4173/?example=written-answer) | **Answer question** opens a labeled field for the warehouse name the Auditor needs. |

The replay holds at a pending human question. Closing it leaves the request
open. Answering updates the roster and records an event you can inspect
before continuing. Going back retains the answer within that replay.
Restarting the replay or reloading the example clears the choice. Example
answers stay in memory. The live preview continues to use read-only snapshots.

## Design system

Open the [standalone Design System](catalogue.html) directly, or use the
[local Design System](http://127.0.0.1:4173/design-system) while the preview
server is running. Its examples run on fixture data and use the same components
as the dashboard.

| Section | What to try |
| --- | --- |
| [Foundations](catalogue.html#foundations) | Inspect the shared palette, type, spacing, corner shapes and icon set. |
| [Navigation and controls](catalogue.html#navigation) | Explore workspace navigation, current operator status, the intake button, settings gear, period and source controls. |
| [Buttons](catalogue.html#buttons) | Compare primary, secondary, text, icon, destructive and intake actions. Check their focus, busy and disabled states. |
| [Session workflow](catalogue.html#workflow) | Compare dependencies, try the decision and written-answer dialogs, inspect the agent roster and review the step states. |
| [Agent directory](catalogue.html#agents) | Search the twelve roles and open a definition. |
| [Metrics and charts](catalogue.html#metrics) | Change the period, focus a token bar, and compare delivery pace and outcomes. |
| [Tables](catalogue.html#tables) | Search and filter events, switch layouts, sort by time, page through results and open a row. |
| [Issues and milestones](catalogue.html#board) | Filter by milestone and inspect active, saved and new issues using the shared drawer. |
| [Activity and feedback](catalogue.html#activity) | Compare compact and detailed events, runtime diagnostics, loading, empty and stale states. |
| [Configuration](catalogue.html#config) | Try guided project setup, shared connections, switch states and the standalone Telegram example. |

The visual references were Sujon Hossain's
[dashboard motion study](https://dribbble.com/shots/27567784-Finance-Dashboard-Design)
and [transaction table](https://dribbble.com/shots/27429346-Finance-Dashboard).

## Connect to Symphony

With Node.js 20 or newer, start the preview in replay mode.

```sh
node dashboard-template/serve.mjs
```

Open the [local preview](http://127.0.0.1:4173/). To show read-only observations
from a running local instance, start the preview with its port and select
**Local runtime**.

```sh
SYMPHONY_PORT=4000 node dashboard-template/serve.mjs
```

`FACTORY_PORT` changes the preview port. With `SYMPHONY_PORT` set, the loopback
server forwards `GET /api/v1/state` to the selected local runtime.

Live mode polls four seconds after each response. It shows the selected issue,
elapsed time, runtime counters, observed events and token changes between
samples. An empty runtime shows idle stations. A connection failure keeps the
last snapshot visible and marks it stale. Historical run outcomes and daily
totals in **Example replay** belong to the fixture.

## Preview a specialist observation

The Phoenix dashboard reads specialist activity directly from confirmed Codex
child threads. The coordinator reports its stage separately. A specialist can
participate in several stages. [Runtime observations](../docs/ARCHITECTURE.md#how-the-dashboard-knows-who-is-working)

The standalone Node preview also accepts a local observation file so you can
try a handoff with sample data. Set `FACTORY_AGENT_FEED` to the file's path
when starting the preview.
Replace the example IDs and time with values from the running session. Publish
each update by replacing the file atomically.

```json
{
  "observations": [
    {
      "issue_identifier": "INV-248",
      "session_id": "example-session-id",
      "reported_at": "2026-11-18T15:30:00Z",
      "stage": "audit",
      "agent": "auditor",
      "status": "working",
      "handoff_from": "tasker",
      "completed_stages": ["plan", "clarify", "task"],
      "activity": "Checking the task breakdown against the acceptance criteria."
    }
  ]
}
```

The preview uses the newest matching issue and session report. The browser also
accepts the same observation in a running or blocked entry's `factory` field.
The stage and role IDs come from [workflow.js](workflow.js). Status values are
`working`, `waiting`, `idle` and `complete`. The handoff, completed stages and
activity are optional. During an active run with no matching role report, the
map shows **Unreported** and the inspector shows available runtime activity.

## Template files

| File | Purpose |
| --- | --- |
| [workflow.js](workflow.js) | Generated copy of the shared stage and role definitions for offline replay |
| [components.js](components.js) and [factory.css](factory.css) | Shared interface components, visuals, status labels and responsive layout |
| [issue-examples.js](issue-examples.js), [issue-drawer.js](issue-drawer.js) and [issue-drawer.css](issue-drawer.css) | Board records and the shared issue drawer with saved evidence, history and sample run control |
| [patterns.js](patterns.js), [session.js](session.js), [event-table.js](event-table.js) and [workspace.js](workspace.js) | Shared charts, workflow, agent details, event table, board, settings and diagnostics |
| [catalogue.html](catalogue.html), [catalogue.js](catalogue.js) and [catalogue.css](catalogue.css) | Standalone Design System with local examples and responsive navigation |
| [manager.html](manager.html), [manager-ui.js](manager-ui.js) and [manager.js](manager.js) | Bootstrap Settings shell, forms shared with the LiveView Settings tabs, and the loopback API client |
| [data.js](data.js) | Replay, example history and normalization of runtime snapshots |
| [app.js](app.js) | Session selection, live updates, analytics, event log and inspection |
| [serve.mjs](serve.mjs) | Optional local server for the template and read-only runtime connection |
