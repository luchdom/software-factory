# Symphony operator dashboard

Open the loopback URL printed by the project launcher. The project
launcher uses [port 4000](http://127.0.0.1:4000/).

Workflow opens at `/`. If you need the previous view, choose **Legacy
dashboard** in the footer or open `/legacy` directly. Choose **Software
Factory** in its header to return. Both screens use the same running process,
so switching views preserves intake, active work, answers and receipts.
Raw GitHub, GitLab, Jira and Asana workflows open directly in legacy
diagnostics, where you can follow their running sessions.

| View | What you can do |
| --- | --- |
| Workflow | Follow a run through its reported stages. Select a stage or specialist to inspect public activity, waits and earlier visits. **Follow session** returns to the current work. Runtime diagnostics are below the map. |
| Board | Filter by milestone, search **All issues**, or open **Needs attention**. Select an issue to inspect its checkpoint, current run, saved changes, registered artifacts and recovery controls. |
| Agents | Browse the workflow's role definitions and inspect the coordinator and specialists observed during the selected run. |
| Analytics | Compare token use and run outcomes for 7 or 14 UTC dates. Each date shows how much of it Symphony observed. |
| Event log | Search retained public events. Open an event to see its issue, run and time. |
| Settings gear | Manage projects, Linear connections and the shared Telegram pairing in managed mode. Find runtime details and enable local browser alerts. |

For a Symphony-owned project, **Session agents** shows the coordinator as soon as Codex opens the session.
Specialists appear when Symphony confirms which session owns their thread. A
completed specialist returns to **Working** when Codex starts another turn on
that thread. Select an agent to see its status and retained activity. An empty roster
means Symphony has yet to observe a thread for the selected session.

The dashboard updates as Symphony runs. It checks the Linear project about
every 30 seconds. Use **Refresh board** to check sooner. Both updates keep your
current view, search, selected issue, open details pane, and expanded sections
while the issue remains in that view. The contents continue to update.

## Operate an externally controlled project

When the profile uses an external controller, look for **External project workflow** on
the Workflow view or open the current issue. The panel shows the issue, run
ID, phase, stage, active role, latest summary and next action reported by
the controller. This is the current assignment in the registered product worktree.
Settings identifies the intake owner.

| Control | Effect |
| --- | --- |
| **Pause intake** | Stops new issue pickup and Backlog promotion for this project. Its current run can finish, including a verified merge. |
| **Resume intake** | Allows new pickup and promotion under the selected profile. A held assignment keeps its slot. |
| **Stop current run** | Shows the target. **Confirm stop** pauses intake and holds that exact run. Its worktree and evidence stay available. |
| **Resume held run** | Continues the same issue after the previous writer has exited and pauses new pickup. Choose **Resume intake** afterward if you want to keep taking issues. |

A compatible controller can handle project actions through a shared Telegram
receiver. Confirm an action on the card for the intended project and issue.

If the dashboard reports that the controller is unavailable, inspect the
external controller on the Mac and read status again. The dashboard disables
writable controls until it can reach the controller. Refresh the current
issue if its run changed before confirmation. [Shared profile settings](PROJECT-PROFILES.md#choose-who-owns-intake-and-completion)

## Switch projects and control intake

Open the dashboard's **Settings → Projects** tab. Choose a saved profile and
select **Activate**. Symphony pauses the outgoing intake owner and shows
work that needs to finish before releasing it. If **Cancel switch** is
available, it keeps or restores the previous project paused. A native issue
can finish an admitted retry or use its saved owner answer during the
switch. To handle a hold that requires other action, cancel the switch and
open the issue. Settings opens on the destination dashboard once it is ready.
Use its navigation to follow Workflow, Board and Analytics.

**Pause intake** stops new work for the active profile and lets its current
assignment finish. **Resume intake** enables new pickup under that profile's
own Backlog setting. Use the single intake button in the dashboard header.
The paired Telegram chat uses the same owner controls.

Run `python3 -B scripts/symphony_manager.py status` from the Symphony
checkout to read the active project, intake and handoff phase. Include
`--port` if you chose a different manager port. A rejected operation can
report an operation ID and a redacted last error. Match the ID in the
manager's log to find its recorded phase.
[Manager setup](PROJECT-PROFILES.md#set-up-profiles-in-the-dashboard)

## Queue an issue from the Board

Open **Board** and select **Move to Todo** on a Backlog card. The project
controller checks the current issue, its dependencies, saved holds and team
states. The card moves after Linear confirms the change. If confirmation is
unavailable, refresh the board before trying again. You can queue an issue
while intake is paused or automatic Backlog promotion is off. Intake
determines when the queued issue can start.

The **Blocked** lane includes issues marked Blocked in Linear and issues
with a current runtime blocker or owner request. When the Linear status
differs, the card shows it separately. Use **Review decision** or **Answer
question** for a current Symphony request, or open the issue title to
inspect dependencies and saved work. **Waiting for owner · Telegram** means
External controller is holding the question in its paired private chat.

## Understand a stage result

Select **Acceptance** or another stage on the session map. Its inspector
shows the reason and next action recorded for that occurrence. Earlier
visits keep their own results. If an older run saved only an outcome,
open the issue's saved work for its QA, review and acceptance reports.
New failed and blocked stage reports require a reason.

**Failed** means a reported check found a problem. **Blocked** means a
prerequisite prevented the check from completing. Older sessions keep the
outcome their coordinator originally reported. **Held** is the scheduler's
state for the issue after a run ends.

For a trusted project, entering its verification stage runs the checks
configured on the host. Projects can restore dependencies and run their
pinned build and browser tests. When a machine prerequisite
needs attention, the owner request identifies the step and what to fix.
Choose **Retry the checks** once the prerequisite is ready. The coordinator
acknowledges your answer and requests another check on the same stage.
If the source changed or the host could not verify the previous attempt,
the available action may be **Start a fresh QA check**. **Keep the issue
on hold** records the blocker and leaves the work available for a later run.
The separate **Host E2E** action remains available for a manual browser
check. [Trusted verification settings](PROJECT-PROFILES.md#run-verification-on-the-host)

## Review local project work

The page heading identifies the selected project. When an issue run finishes
under a Symphony-owned project profile, **Awaiting review** appears on that issue. Open its
saved changes and session history. Use **Review another run** to enter an
instruction and **Queue another run** to request another pass on the same
worktree. The existing intake setting determines when it starts. A stopped or
interrupted profile run can also be reviewed and queued from its saved issue.

A profile can supply a browser verification command. Open **Host E2E** to run
it or inspect its last receipt. With no command configured, the control
explains how to enable it. [Project profiles](PROJECT-PROFILES.md)

In the issue drawer, **Waiting for owner** means the worker is still active
and can receive your answer. A protective hold keeps a second attempt from
starting on that issue. **Held** in **Current run** means the worker is gone
and the scheduler is holding the issue. The request shows whether an answer
has been saved and when you can queue the next run.

## See outcomes and session history

**Milestones** groups issues by their actual Linear milestone assignment. Each
count shows Done issues against the current assigned scope; canceled and
duplicate issues are excluded. A milestone with a transferred integration
requirement remains incomplete until that follow-up is Done. Issues without
an assignment are shown separately.

Open an issue's **Session history** to choose a run, filter observable event
types, and load older events. Entries include timestamps, public agent messages,
command and tool summaries, and run outcomes. A finished session does not mean
the Linear issue is Done. Your selected run and open sections remain selected
during updates.

History is recorded from this runtime version onward. Older work is represented
by its saved Workpad, not a reconstructed transcript. The private history store
under `.symphony/history` retains up to 50 runs and 1,000 events per run, with
4,000 UTF-8 bytes per text entry. The view reports missing or truncated history.
Private reasoning, raw protocol payloads, tool arguments/results, and terminal
output dumps are not recorded.

For a raw `WORKFLOW.md` launch, the Factory event log and saved sessions
require a verified Linear project. To read an older run saved before Symphony
recorded its project, open **Legacy dashboard**, select its issue, then open
**Session history**. Raw projects that reuse one workspace root share its
50-run retention limit. Each bound project profile has its own history store.

## Let the squad choose the next ready goal

On a Symphony-owned project, the scheduler checks for an existing assignment. If the slot is free, it ranks eligible Todo issues by priority, oldest creation time and issue identifier. It starts the Workflow Coordinator after a second read confirms the selection. Paused, busy and empty polls start zero agents.

Open **Settings → Projects** and edit the saved profile. A directly launched
profile has a **Workflow** tab. Confirm the Linear project and choose
**Promote Backlog issues**. Saving writes the product's `.ai/workflow.json`.
If the file is missing or invalid, the dashboard links to the settings that
repair it. Switching promotion off keeps Todo intake and the current run
available. External controller uses the same switch for promotion.
A raw workflow can opt into Product Manager and Staff Engineer review.
[Project intake settings](PROJECT-PROFILES.md#set-backlog-promotion-in-the-product)

With native merge delivery, the issue details show publication progress and waiting checks. After the PR merges and Linear confirms Done, the project’s paired Telegram chat receives the issue and PR links and the merge commit. An unavailable pairing queues the message. If Telegram may already have received it, issue details show that its delivery is unconfirmed.

Raw Symphony workflows enable their native reviewer through this setting.

```yaml
agent:
  backlog_review_enabled: true
  backlog_review_cooldown_ms: 600000
```

Keep Backlog outside `tracker.active_states`. The review chooses work; it does
not bypass a missing owner decision or turn a failed acceptance check into a
pass. Keep each project’s scope and approval rules in its workflow.

## Control intake and a run

These controls describe Symphony-owned and raw workflows. For an externally controlled
profile, use the [External project controls](#operate-an-externally-controlled-project).

- **Pause intake** stops new issues, retries and Backlog reviews from starting. Current runs
  continue.
- **Stop current run** pauses intake, stops the selected run, and holds the
  issue. Its workspace stays available.
- **Saved instruction** holds the instruction for the next turn or resumed run.
- **Review return to Todo** opens a form for the selected issue. Returning it
  requires paused intake, no active runs, a current
  checkpoint, and your confirmation. A separate **Resume intake** starts
  dispatching eligible Todo issues.

The pause, holds, and instructions survive restarts. They are stored in
`.symphony/operator-state.json` under the workspace root. If Symphony cannot
read the file safely, it pauses intake and reports the problem.

New raw-runtime stops, intake decisions, and saved instructions belong to the
verified tracker and workspace scope that accepted them. If an issue moves
to another tracker project that uses the same workspace root, the receiving
runtime uses its own controls and instructions.

Older raw stop records lack a tracker scope. Symphony keeps their scheduler
hold until an operator completes guarded recovery in the local dashboard or
paired Telegram. The scoped API omits those holds and directs a recovery
request to the dashboard with the code `legacy_hold_requires_review`.

Older raw instructions also lack a tracker scope. To recover one, open the
private `.symphony/operator-state.json` on the host and look for the issue's
Linear UUID in the top-level `instructions` object. Confirm that the text
belongs to the current issue, then enter it in **Saved instruction** on that
issue. Symphony uses the reviewed copy for that scope's workers. The original
stays in the private file.

Restart Symphony after changing the raw runtime's workspace root so it can
open the new root's operator state and history.

## Inspect and operate Symphony over local HTTP

The operator API is off by default. To enable it, supply both
`SYMPHONY_OPERATOR_READ_TOKEN` and `SYMPHONY_OPERATOR_WRITE_TOKEN` in the
host's launch environment and restart Symphony. Use two different random
tokens. The host consumes both before it starts a worker. Keep the tokens out
of workflow files, project profiles, command arguments, and logs.

Connect directly to the loopback dashboard. The API binds the credentials to
the launcher-verified profile, tracker project, and local state root. For a
raw runtime, it binds them to the canonical workflow and workspace paths and
the configured Linear service and project. At startup Symphony resolves the
workspace root and creates the directory if needed. Restart Symphony after
changing that root or rotating credentials.

Send an `Authorization: Bearer` header. Either token grants read access.
The write token is required for every POST. The examples use port 4020. Pass the header through standard input to keep the token out
of curl's arguments.

```sh
printf 'header = "Authorization: Bearer %s"\n' "$SYMPHONY_OPERATOR_READ_TOKEN" |
  curl --silent --show-error --fail-with-body --config - \
    "http://127.0.0.1:4020/api/operator/v1/status"
```

| Read | Result |
| --- | --- |
| `GET /api/operator/v1/status` | The runtime's opaque `scope`, profile ID, intake, issue revisions, active attempts, holds, owner requests and receipts, verification, Telegram pairing, and metrics health. |
| `GET /api/operator/v1/coordinator/next` | Preview the native scheduler's selection for the given project, board and workflow fingerprint. |
| `POST /api/operator/v1/coordinator/next` | Run one selection pass with the write token. The response identifies the issue and whether it started, or explains that intake is paused, the project is busy, or the queue changed. [CLI commands](PROJECT-PROFILES.md#run-the-native-coordinator) |
| `GET /api/operator/v1/status?issue_id=<id>` | Evidence about one exact issue UUID in this runtime. Use this read to check the current source fingerprint before recovery. |
| `GET /api/operator/v1/status?operation_id=<id>` | The runtime identity and one retained operation. |
| `GET /api/operator/v1/operations/<id>` | A retained or original owner operation with its state, outcome code, and safe next action. |

Status and receipt responses contain IDs, timestamps, and known outcome
states. Workpad text, private replies, bearer tokens, pairing links, local
paths, and command output stay private. The redacted Telegram status tells
you whether the bot is paired, needs setup, or has a connection issue.

Submit a JSON object to `POST /api/operator/v1/operations`. Copy the exact
`scope` and target IDs from a fresh status read. Choose a unique,
URL-safe `operation_id`, such as a UUID. Send the same body when retrying
that operation.

```sh
printf 'header = "Authorization: Bearer %s"\n' "$SYMPHONY_OPERATOR_WRITE_TOKEN" |
  curl --silent --show-error --fail-with-body --config - \
    --json '{"scope":"<scope>","operation_id":"<uuid>","action":"pause","target":{}}' \
    "http://127.0.0.1:4020/api/operator/v1/operations"
```

| Action | Target fields and guard |
| --- | --- |
| `pause`, `resume_intake` | Empty target. Resuming requires a current board and an idle host verifier. |
| `stop_attempt` | `issue_id`, `attempt_id`. Stops only that active attempt and preserves its workspace. |
| `requeue_hold` | `issue_id`, `revision`, `hold_id`, and optional `note`. Releases the matching review or stop hold in a bound profile and leaves the Linear state as it is. |
| `verify` | `issue_id`, `revision`. Paused intake, no active runs, and the current project and workspace are required. The host uses the configured command. |
| `return_to_todo` | `issue_id`, `revision`, and a nonempty `note`. Rechecks the Workpad, dependencies, paused and idle runtime, and any required passing host receipt before moving the issue. |
| `reconcile_owner_receipt` | `original_operation_id` from an existing numbered Workpad answer. Rechecks the exact journal and provider state before confirming or continuing an eligible write. |

Look for HTTP 202 and poll the returned operation ID while its state is
`pending`. A terminal receipt can be `applied`, `rejected`, or
`uncertain`. The codes distinguish stale targets, missing records, unavailable
services, and unconfirmed effects. An HTTP 401 means the bearer is missing or
invalid. HTTP 403 covers a read token used for a write, a non-loopback request,
or a scope mismatch. HTTP 409 means the operation ID already belongs to a
different action or target. If the API returns `operator_call_unconfirmed`,
look up the operation ID before submitting another action. The runtime may
have received the request before its reply was lost.

Symphony keeps up to 200 API receipts in the private `.symphony` directory of
the scoped state root. Identical retries use a retained result. An interrupted
operation remains uncertain. Inspect the current state before starting a
new action. An uncertain owner reconciliation can recheck the original
journal using the same operation ID and target, even after restart or
after the Workpad has been marked resolved. Use the browser or paired
Telegram to enter an answer.

## Verify Chromium on the Mac

Pause intake and wait for active runs to stop. Select the affected issue and
choose **Run E2E on this Mac**. A bound profile uses its configured command.
The raw launcher uses `node scripts/workspace.mjs e2e` after checking that
the issue checkout matches the repository origin. The operator process can
launch Chromium when the macOS worker sandbox denies its Mach registration.

Read **Browser tests on this Mac** beside the saved blocker. Open **Verification output** for
the full fingerprint and log. The
receipt binds the exit result to the runtime, issue, command, and current
Git checkout and working files. Source or command changes mark it stale.
An interrupted check requires a fresh run. A saved Mach registration blocker requires a
current passing receipt before **Return to Todo**. Continue the remaining
delivery gates using the issue workpad.

## Share the paired Telegram bot

For managed projects, open **Settings → Telegram** and choose an
existing profile with an enrolled private chat. First-time pairing uses the
standalone process described below. The managed receiver keeps pending
replies with their original project and request. The Telegram tab shows when the
receiver is unavailable and retains the saved pairing for recovery. If a
question expires, use `/status` in the active project's chat to get a fresh
question.

The operator can enroll the existing private bot in a local shared receiver, for example to receive choices from an external controller while Symphony is stopped. Enrollment verifies the original bot and paired owner and preserves the credential in this profile's private file. Start the upgraded dashboard after enrollment. With shared delivery, the dashboard reads incoming messages from the receiver's private Unix socket and sends its replies through Telegram. A receiver outage appears as a connection error. Previously issued session buttons can be refreshed with `/status` after a dashboard restart.

For a registered externally controlled project the shared receiver routes its intake and run commands to that project's controller. Native Symphony commands go to the enrolled Symphony profile. choices from an external controller carry their original project and run IDs.  [External project controls](#operate-an-externally-controlled-project)

## Pair Telegram

1. Create a dedicated bot using [BotFather](https://t.me/BotFather) and
   `/newbot`.
2. On the Mac, open **Telegram**, paste the bot token
   into **Bot token**, and select **Connect dedicated bot**.
3. Open **Pair my private Telegram chat** and press **Start** in Telegram
   within 15 minutes. The dashboard shows **connected** once pairing completes.

The bot sends saved blockers to that private chat. **Run browser tests on Mac**
pauses intake and starts the check when no agents are running. **Review return
to Todo** asks for confirmation before moving the issue. Send `/status` for
current blockers and fresh buttons.

Send `/help` in the paired chat to see every command. `/progress` shows which
issues are running, waiting to retry, or stopped. Each report names the issue,
shows its last saved stage and next step when available, and tells you if it
needs your attention. For a running issue, it includes the time spent and the
latest recorded activity. Send `/progress DEMO-179` to check one issue, even
when it has no active run. Replace `DEMO-179` with the issue number you want.

To test phone replies, open **Telegram** on the dashboard and choose
**Send test question**, or send `/test` to the bot. The message clearly says
it is a test and offers **Option 1** to accept or **Option 2** to decline.
Either choice updates the dashboard's last test result. It does not change
Linear, intake, holds, or a worker. The test result is kept until the runtime
restarts.

Send `/intake` to see whether intake is on. Choose **Pause intake** to stop new
runs and retries. To start queued work, choose **Review resume intake**, then
**Confirm resume intake**. The bot checks that the dashboard has current Linear
data and that no host test is running. Intake buttons expire after five
minutes or a restart.

The bot polls Telegram over HTTPS while the Mac and Symphony are running.
The local JSON file contains the bot token and paired chat and user IDs in
plain text. Symphony writes it with owner-only permissions (`0600`).

| Launcher | Telegram credential file |
| --- | --- |
| Project profile | `<state-home>/projects/<profile-id>/.symphony/telegram.json`. The default state home is `~/.local/state/software-factory`. |
| Legacy raw workflow | `~/.config/software-factory/<workspace-name>/telegram.json`.  |

Restart with the same profile ID and state home to reuse the pairing.
The in-memory catalogue shows **Preview only**.

To rotate the token, stop Symphony, revoke the old token in BotFather, move the
local credential file out of that location, restart, and pair the new token.

If a running raw workflow switches tracker projects or services, Telegram
shows **Unavailable**. Restore the original tracker configuration and send
`/status` for fresh buttons, or restart Symphony with the intended workflow
and workspace to use the new tracker.

## Answer a coordinator question

In Workflow, an agent-to-agent wait identifies the two participants. **View
request** opens the question so you can see who is waiting. When the
coordinator needs you, choose **Review decision** for numbered options or
**Answer question** for a written reply. A recommended option includes its
explanation. Select your answer and use **Save answer**. You can also reply
from the paired Telegram chat. The first accepted answer applies to both
channels.

**Answer saved** means Symphony holds the reply for this request. **Reply
received** means the bound worker acknowledged it. If the worker exits first,
the issue stays on hold. After saving the answer, use **Queue next run** when
available. The next authorized run on the same issue and worktree reads the
saved reply. Other issues continue according to the current intake setting.

A legacy Workpad question uses a Linear receipt. Its details show the receipt,
Workpad and queue results separately. If a write was interrupted, **Check
answer status** reads the original operation. A later edit to the Workpad can
require manual reconciliation.

Each runtime keeps up to 64 settled owner replies and Workpad operations within
512 KiB of local history, newest first. Symphony trims settled history first
when active state needs space. Open requests, uncertain writes, and operations
being recorded keep their original evidence. Inspect or reconcile a retained
Workpad operation by its original ID from the same runtime scope. Workpad
operations and their pending holds belong to the selected raw workflow and
tracker project, even when runtimes share a workspace root. The immutable
receipt remains on the Linear issue when Symphony trims its local record.

[Runtime ownership](ARCHITECTURE.md#operator-write-boundaries)

## Answer owner questions in Telegram

For a structured owner question, the message contains the question, each option's
label and full description, and the recommendation when one is provided. Tap
**Option 1**, **Option 2**, or **Option 3** to select that answer. The tap is the
approval; there is no second confirmation. The bot confirms what it recorded
and whether the issue returned to Todo. Other running issues continue.

Buttons belong to one private paired chat, message and saved question. A changed
question, expired button, or restart requires fresh buttons from `/status`.
Repeated or conflicting taps cannot replace the first verified answer. The bot
does not shorten option descriptions to make them fit; malformed or oversized
questions need correction before they can offer approval buttons.

The answer is saved in an immutable Linear comment before any Workpad or status
change. If the Workpad changes during the operation, the answer remains recorded
and the bot leaves the newer Workpad untouched. Dependencies, manual holds,
verification requirements, or unavailable readiness data can prevent Todo while
the answer stays saved. Intake is never enabled by an answer button. An uncertain
write is reported as unconfirmed, and recovery checks the existing receipt
instead of silently submitting another answer.

A verified answer and fresh question check clear the decision-only labels
`needs-decision` and `human-decision` before updating the Workpad, even if a
dependency still prevents Todo. A failed cleanup leaves the pending question
available for a safe retry of the recorded answer.
The intake owner can reconsider the issue when that dependency finishes.
Broader labels such as
`needs-human`, `operator-hold`, and `do-not-start` remain separate holds.
Agents should use the canonical decision status for a structured question
instead of adding a broad human hold solely for that question.

Agents publish a question near the top of their single `## Symphony Workpad`
with `Decision status: waiting for owner` and one block in this form:

```symphony-decision
{"id":"account-policy-v1","question":"Which account policy should the first local version use?","options":[{"id":"1","label":"Use local accounts","description":"Use app-owned accounts with ASP.NET Core Identity and SQLite. Allow entry before email verification. Deliver ordinary sign-in in DEMO-180."},{"id":"2","label":"Require verified email","description":"Require mailbox verification before workspace entry. Plan the email delivery capability and its approval before implementation."}],"recommended":"1"}
```

The decision ID is a stable slug of at most 80 characters. The question allows
400 characters, each option label 80, and each description 700. Offer exactly
two or three consecutive option IDs, starting at `1`. The recommendation is
optional. Change the decision ID when its meaning or options change. Keep all
approval consequences in the message; do not make a choice depend on an unseen
proposal. Keep only the current question in a `symphony-decision` fence; retain
older questions in their receipts or ordinary prose/JSON blocks. Older
prose-only questions remain available in Linear. For a written answer in
the dashboard or Telegram, use a coordinator question.
[Answer a coordinator question](#answer-a-coordinator-question)

The runtime reserves only the target issue during the operation. It rechecks
Linear before writes, but Linear offers no revision compare-and-set for these
mutations. Detected concurrent edits stop automatic promotion; immutable
receipts preserve the actual owner answer for reconciliation.

## Dashboard components

The [style guide](DASHBOARD-STYLE-GUIDE.md) defines layout, typography,
buttons, badges, and interaction states for the dashboard.
