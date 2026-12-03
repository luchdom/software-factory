# Runtime architecture

The project launcher binds one Symphony process to one Linear project and one
product repository. Symphony hosts the shared workflow definitions and dashboard.
The profile selects the service that can claim issues. The product
repository provides the code, architecture, design system and test commands.
[Project profile contract](PROJECT-PROFILES.md) · [Upstream specification](../SPEC.md)

## System overview

```mermaid
flowchart LR
    Profile["Project profile and shared workflow"] --> Runtime["Symphony process"]
    Profile --> Owner["External controller project controller when selected"]
    Runtime <-->|"private control socket"| Owner
    Runtime -->|"reads board"| Linear["Selected Linear project"]
    Runtime --> Native["Native scheduler when selected"]
    Native <--> Linear
    Owner <--> Linear
    Native --> Host["Host checks Git and registers the issue"]
    Owner --> Host
    Host --> Tree["Product .ai/worktrees/issue"]
    Host --> Records["Product .ai/work/registered-folder"]
    Native --> Worker["Codex in the linked worktree"]
    Owner --> Worker
    Worker --> Tree
    Worker --> Records
    Runtime <--> State["Project operator state and history"]
    Browser["Operator dashboard"] <--> Runtime
```

The launcher validates the primary Git checkout and expected origin before
starting the Elixir service. The selected project and workflow stay fixed for
the lifetime of the process. Each profile reads the board and promotion
preference from the product's required `.ai/workflow.json`. If setup is
incomplete, the launcher starts only the local Settings dashboard. A save
uses the verified checkout and rejects stale edits. The launcher retains the
profile and port locks through setup and obtains the board lock before it
starts workers. Native intake checks the file before new pickup, before a
Backlog check and immediately before the tracker update. The workflow
fingerprint binds the settings path and board, so a toggle preserves active
assignments and their approvals. The host records each provider issue and its
registered Git branch, pinned base, worktree and artifact folder. Each worker
starts in the verified worktree. The dashboard reads saved work through the
same host binding. A product can use the raw workflow CLI to keep its previous
workspace, permissions and reload behavior. [Launcher](../scripts/symphony_project.py)
· [Workspace helper](../scripts/symphony_workspace.py) · [Elixir CLI](../elixir/lib/symphony_elixir/cli.ex)

## Components and ownership

A Symphony-owned profile starts the native scheduler. An externally controlled
profile starts the observer in its place. The observer reads the registered
controller's project, intake setting and current assignment through an
owner-only Unix socket. The controller owns new claims, retries, promotions,
verification and publication for that project. Symphony still reads Linear
for the board. An unavailable controller leaves the observer without writable
controls. [Profile settings](PROJECT-PROFILES.md#choose-who-owns-intake-and-completion) ·
[Observer](../elixir/lib/symphony_elixir/external_project_observer.ex) ·
[Control client](../elixir/lib/symphony_elixir/external_project_control.ex)

| Area | Responsibility | Source |
| --- | --- | --- |
| Project management | A loopback service stores profiles and shared connections and supervises the selected local dashboard. It serializes owner changes and waits for the outgoing runner to confirm that it is safe to release. | [Manager](../scripts/symphony_manager.py) · [Profile store](../scripts/symphony_manager_profiles.py) |
| Workflow and configuration | YAML front matter supplies settings through Ecto changesets. Solid renders the Markdown prompt. Profile sessions pin their startup settings. Raw workflow sessions keep the last valid config on reload errors. | [Workflow](../elixir/lib/symphony_elixir/workflow.ex) · [Config](../elixir/lib/symphony_elixir/config/schema.ex) · [WorkflowStore](../elixir/lib/symphony_elixir/workflow_store.ex) · [PromptBuilder](../elixir/lib/symphony_elixir/prompt_builder.ex) |
| Scheduling | The Orchestrator owns claims, dispatch, concurrency, operator holds, retry, and reconciliation. Its OTP supervisor restarts scheduler and worker task supervision together. | [Orchestrator](../elixir/lib/symphony_elixir/orchestrator.ex) · [AgentRuntimeSupervisor](../elixir/lib/symphony_elixir/agent_runtime_supervisor.ex) |
| Workers | Workspace owns per-issue paths and lifecycle hooks. AgentRunner starts or continues Codex turns. AppServer handles the JSON-RPC stream and provider-native tools. | [Workspace](../elixir/lib/symphony_elixir/workspace.ex) · [AgentRunner](../elixir/lib/symphony_elixir/agent_runner.ex) · [AppServer](../elixir/lib/symphony_elixir/codex/app_server.ex) |
| Tracker | The tracker boundary normalizes issues for scheduling. The Linear adapter and its authenticated Req client serve the POS profile. | [Tracker](../elixir/lib/symphony_elixir/tracker.ex) · [Linear adapter](../elixir/lib/symphony_elixir/linear/adapter.ex) · [Linear client](../elixir/lib/symphony_elixir/linear/client.ex) |
| Operator controls | OperatorBoard refreshes project and Workpad evidence and coordinates guarded actions. OperatorVerification owns host receipts. OperatorDecision applies answers to legacy Workpad questions. OperatorRequest records project questions, answers and delivery acknowledgements. | [OperatorBoard](../elixir/lib/symphony_elixir/operator_board.ex) · [OperatorVerification](../elixir/lib/symphony_elixir/operator_verification.ex) · [OperatorDecision](../elixir/lib/symphony_elixir/operator_decision.ex) · [OperatorRequest](../elixir/lib/symphony_elixir/operator_request.ex) |
| Observability | Phoenix LiveView serves `/` through Bandit and receives updates through PubSub. The JSON API exposes runtime state and a scheduler refresh request under `/api/v1/`. Shared styles and components are owned by the dashboard. | [Router](../elixir/lib/symphony_elixir_web/router.ex) · [Web modules](../elixir/lib/symphony_elixir_web/) · [Style guide](DASHBOARD-STYLE-GUIDE.md) |

Keep runtime changes in [symphony_elixir/](../elixir/lib/symphony_elixir/),
Phoenix presentation in [symphony_elixir_web/](../elixir/lib/symphony_elixir_web/),
and behavior checks in [elixir/test/](../elixir/test/). The mise toolchain selects
Elixir 1.19.5 and Erlang/OTP 28. Mix declares dependencies and locks versions.
[Toolchain](../elixir/mise.toml) · [Manifest](../elixir/mix.exs) · [Lockfile](../elixir/mix.lock)

## How the dashboard knows who is working

The selected workflow declares its stages and role definitions under
`workflow_reporting` in its front matter. The project launcher validates
the definition and passes it to the runtime. An external controller can also read the resolved
portable instructions, project board states and delivery boundary. It records
the workflow digest with the assignment. Its observer shows the stage and
active role reported by the controller. The native Symphony flow uses
confirmed Codex thread activity. The standalone HTML uses a generated copy
of the original Symphony example for offline replay. After changing that example, run
`python3 -B scripts/generate_dashboard_workflow.py` from the repository root.
Use `--check` to detect an outdated copy.
[Portable Software Factory definition](../workflows/software-factory-v1.md) ·
[Native example and reporting instructions](../workflows/WORKFLOW.md) ·
[Generator](../scripts/generate_dashboard_workflow.py)

In a native Symphony session, the coordinator reports stage entry and finish through `symphony_report`.
Each entry gets an occurrence ID, so a new visit to the same stage has its
own outcome. A blocked, failed or interrupted occurrence can retain a
short public reason and next action. The bound Codex thread identifies the coordinator. When Codex
reports specialist activity, Symphony reads the child thread's metadata and
checks its parent before adding it to the roster. Two agents with the same
role can therefore have different states. The
session inspector shows public activity and reported waits. A missing report
leaves the stage unknown. These observations let the operator follow the
workflow while the coordinator and its specialists decide how to proceed.
[Workflow observations](../elixir/lib/symphony_elixir/workflow_reporting.ex) ·
[Session history](../elixir/lib/symphony_elixir/run_history.ex)

A project profile fixes its scope at startup. A raw workflow can switch its
Linear project while the process runs. The Factory dashboard matches each
Board response, worker attempt and saved checkpoint to the scope that
produced it. When the project changes, it clears the previous selection
and open forms. New raw stop holds and saved instructions belong to the
project that recorded them, even if the same Linear issue moves between
projects. Each process opens its operator state and history under one
workspace root. Restart on the new root when changing that directory. The
local operator API keeps its startup binding until restart.
[Scope identity](../elixir/lib/symphony_elixir/operator_scope.ex) ·
[Operator recovery](OPERATOR-DASHBOARD.md#control-intake-and-a-run)

The Board sends an explicit move to the current project's intake owner.
Symphony serializes the move in its scheduler. The external controller receives it through
the private controller socket and serializes it with its queue and assignment
changes. Each owner checks fresh issue and team evidence, writes the target
Linear state once, and reads back that state before confirming the move.
The Blocked lane can also group current runtime waits while preserving the
underlying Linear status on screen. [Board guard](../elixir/lib/symphony_elixir/board_queue.ex)

At dispatch, the scheduler captures the workflow settings for the attempt.
That worker uses its captured Codex command, permissions, workspace hooks,
timeouts and tracker rules through its last turn and cleanup. A workflow
edit applies to subsequent attempts. [Worker](../elixir/lib/symphony_elixir/agent_runner.ex) ·
[Workspace lifecycle](../elixir/lib/symphony_elixir/workspace.ex)

An operator-controlled project profile can also authorize automatic host
verification. The host selects fixed commands from the profile when the
bound coordinator enters the configured stage. The commands run the issue's
current code with the local account's access. The result identifies the
attempt, occurrence, verification policy and worktree fingerprint. The
host captures the worktree's source in a private checkout and runs the
configured steps there. The runtime checks the source again before accepting
a passing result. Manual browser
checks keep separate receipts. [Project profiles](PROJECT-PROFILES.md#run-verification-on-the-host)

ProjectMetrics stores dated outcomes and token deltas separately from the
bounded session history. A project can therefore retain daily totals after an
issue's oldest session has expired. The 7- and 14-day views use UTC and carry
coverage information for each date. The collector records gaps when its
observations cannot support a total.
[ProjectMetrics](../elixir/lib/symphony_elixir/project_metrics.ex) ·
[Token accounting](../elixir/docs/token_accounting.md)

## Dispatch and recovery

Managed mode gives each activation one lease tied to the verified profile,
Linear board and intake owner. The active LiveView dashboard mounts the
shared project settings from its Settings tabs. The loopback manager serves
the same forms for first launch and while a dashboard is switching. It
redirects Settings to the active dashboard once ready. The browser API
accepts the manager origin and the verified active dashboard origin.
Changes also require a valid request token. The manager keeps its state and
connections in owner-only files. A project keeps its portable workflow
settings in `.ai/workflow.json`. Workers use the established project worktree
and artifact directory. The selected Linear key goes to the authorized
tracker processes. It is removed from the worker environment.

The manager closes admission before requesting the outgoing owner's Pause.
Symphony and the managed external adapter check the active lease at new
admission. The manager waits for the exact outgoing process and its guarded
status before releasing the slot. It confirms the destination is paused
before granting authority. On interruption it rechecks the saved identity
with admission closed. The dashboard header and paired chat send intake
changes to the same owner. The shared receiver keeps
Telegram reply bindings and acknowledgements scoped to their original
project. [Managed setup and cutover](PROJECT-PROFILES.md#set-up-profiles-in-the-dashboard)

For a versioned Symphony-owned project, Elixir evaluates project occupancy, eligibility, priority, creation time and issue identifier. Codex starts after a fresh board read confirms the assignment. When the profile requests merge delivery, the host records the completed handoff in private operator state. It verifies the QA receipt against the source and checks each independent reviewer's public final result. It then publishes the approved Git tree from the registered worktree. The host checks the PR head, repository rules and merged tree on the remote target before moving the issue to Done. The next assignment fetches this remote branch. [Coordinator](../elixir/lib/symphony_elixir/workflow_coordinator.ex) · [Native delivery](../elixir/lib/symphony_elixir/native_delivery.ex)

The saved delivery phase survives restarts. The host reads GitHub and Linear to reconcile an interrupted write. After Linear confirms Done, the Telegram notice can proceed independently of intake. A confirmed send stores its message ID in bounded operator history. Pending notices survive history compaction. An interrupted send with an unknown outcome is flagged for the operator because Telegram cannot deduplicate a replay.

For externally controlled delivery, the registered service stores the selected project,
current assignment, worker thread, policy digest and receipts on the Mac.
Pause prevents new claims and promotions. Stop records the exact run and
holds it. Resuming a stopped run continues the same assignment and pauses
new pickup. A merge
requires current checks, a matching pull request, and proof that the merged
change reached the registered target before Linear can move to Done. A lost
provider reply leaves the assignment occupied while the service reconciles it.
[Operator controls](OPERATOR-DASHBOARD.md#operate-an-externally-controlled-project)

Symphony-owned delivery uses the following dispatch and recovery sequence.

A versioned native Software Factory profile delegates selection to the same Elixir coordinator for the timer and operator commands. It reads the project's ready and started issues across pages, checks local assignments and holds, and ranks eligible Todos. Before dispatch it repeats the board selection and reads the selected issue by ID. A new owner or higher-priority candidate defers pickup to a fresh pass. Tracker changes after the last read remain possible. The project and issue reservations serialize local worker starts. [Native coordinator](PROJECT-PROFILES.md#run-the-native-coordinator)

1. On each poll the Orchestrator reconciles current runs, validates settings,
   and reads active issues. It checks capacity and revalidates a candidate
   against fresh tracker state before assigning a supervised task.
   [Orchestrator](../elixir/lib/symphony_elixir/orchestrator.ex)
2. Profile mode resolves the issue binding, verifies a linked Git worktree and
   registers a durable artifact folder in the product checkout. The raw workflow
   interface uses its configured workspace and hooks. AgentRunner starts Codex
   in the selected checkout and sends updates to the scheduler and RunHistory.
   [Workspace](../elixir/lib/symphony_elixir/workspace.ex) · [AgentRunner](../elixir/lib/symphony_elixir/agent_runner.ex)
3. Failed attempts can retry with backoff. A generic Codex input request can
   become an in-memory blocked entry. A project coordinator's owner question
   creates a durable hold on its issue before it waits. The scheduler checks
   that hold on dispatch and on recovery. Tracker reconciliation stops runs that leave
   active states. Profile mode preserves the linked worktree and delivery records.
   Raw workflow mode can clean up terminal workspaces. Paused intake prevents
   new work while reconciliation continues.
   [State machine](../SPEC.md#7-orchestration-state-machine) · [Orchestrator](../elixir/lib/symphony_elixir/orchestrator.ex)
4. OperatorBoard polls Linear independently of worker activity. Failed reads
   retain the last project snapshot and surface an error. On restart, the
   scheduler starts with empty claims and retries and rediscovers eligible
   work from tracker state. Saved Workpads, local holds, and retained history
   provide recovery context.
   [OperatorBoard](../elixir/lib/symphony_elixir/operator_board.ex) · [Restart model](../SPEC.md#143-partial-state-recovery-restart)

## Trust and data

- **Operator access.** The POS workflow configures `127.0.0.1:4000`.
  Loopback binding enables operator controls and a local WebSocket origin list.
  Treat the endpoints as trusted-host interfaces. The JSON refresh endpoint
  requests a scheduler pass.
  [HTTP server](../elixir/lib/symphony_elixir/http_server.ex) · [Router](../elixir/lib/symphony_elixir_web/router.ex)
- **Worker access.** Workspace path checks and the workflow determine where
  the service runs Codex. Profile workers receive the registered worktree and
  artifact directory as their writable roots. The tracker credential stays with
  the host. Raw workflow settings control the permissions and tracker tools
  offered by the legacy launcher.
  [Workspace safety](../SPEC.md#95-safety-invariants) · [App-server tools](../elixir/README.md#how-it-works)
- **Tracker authority.** Linear holds issue states, dependencies, milestones,
  Workpads, and owner-answer receipts. The upstream contract puts normal
  delivery mutations in agent tools. This fork also supports the guarded
  operator return, owner-answer, Backlog promotion and verified native completion operations.
  [Tracker write contract](../SPEC.md#115-tracker-writes-and-agent-tools-important-boundary) · [Operator guide](OPERATOR-DASHBOARD.md)
- **Local state.** Operator state, verification receipts, review cooldown and
  bounded session history live in `.symphony/` under the private profile state
  root or the raw launcher's workspace root. An unreadable operator state pauses intake. History keeps public
  updates and activity summaries. Telegram credentials and pairing use the
  owner-only configuration file identified in the operator guide.
  [OperatorState](../elixir/lib/symphony_elixir/operator_state.ex) · [RunHistory](../elixir/lib/symphony_elixir/run_history.ex) · [Telegram storage](OPERATOR-DASHBOARD.md#pair-telegram)

A shared Telegram enrollment adds an independent receiver for incoming updates. It reads the existing private bot credential and supplies the profile's queue through an owner-only local socket. The dashboard acknowledges its queue with the next processed update ID. Its outgoing Telegram calls and authorization checks still use the selected operator scope. A missing receiver leaves queued work with that receiver. [Shared bot operation](OPERATOR-DASHBOARD.md#share-the-paired-telegram-bot)

## Operator write boundaries

| Flow | Guard and failure handling |
| --- | --- |
| External controller project controls | The observer submits the project, current control revision and exact run for stop or resume-run. The controller rejects stale actions. Its outage disables these controls. The native scheduler cannot take over this board. [External controller controls](OPERATOR-DASHBOARD.md#operate-an-externally-controlled-project) |
| Host E2E and return to Todo | The board requires paused intake and no active run for host E2E. Verification checks the issue origin and runs the fixed command. The receipt is bound to Git HEAD and tracked and nonignored working files. Return to Todo rechecks the Workpad and any required receipt. [Host check and recovery](OPERATOR-DASHBOARD.md#verify-chromium-on-the-mac) |
| Idle Backlog review | Versioned native profiles rank eligible issues in code. A raw workflow can opt into a read-only specialist review. The Orchestrator invalidates the result on intake changes and owns promotion. A fresh project, queue, and prerequisite check precedes the Todo update. Unconfirmed writes or decision comments pause intake for reconciliation. [BacklogReview](../elixir/lib/symphony_elixir/backlog_review.ex) · [Orchestrator](../elixir/lib/symphony_elixir/orchestrator.ex) |
| Legacy Workpad answer | The browser or paired chat submits the current question revision. Symphony verifies the Linear receipt before updating the Workpad or returning the issue to Todo. Linear writes lack revision compare-and-set. Recovery looks up the original operation and checks the latest Workpad and tracker state against its saved evidence. [OperatorDecision](../elixir/lib/symphony_elixir/operator_decision.ex) · [Owner question recovery](OPERATOR-DASHBOARD.md#answer-owner-questions-in-telegram) |
| Coordinator question | The orchestrator records the request and its issue hold together. It preserves the first valid answer across channels. A live coordinator acknowledges the receipt. If its worker exits, an authorized successor for the same issue and worktree can read and acknowledge the saved answer. [OperatorRequest](../elixir/lib/symphony_elixir/operator_request.ex) · [Orchestrator](../elixir/lib/symphony_elixir/orchestrator.ex) |

## Operations and checks

Use the [project launcher](PROJECT-PROFILES.md) to run a product with the
[shared workflow](../workflows/WORKFLOW.md). The
[Project setup](PROJECT-PROFILES.md) covers the manager and profile launcher.

Run `mise exec -- make all` from `elixir/` for the CI gate. Use the
[test guide](../elixir/README.md#testing) when verifying external providers
and the [logging guide](../elixir/docs/logging.md) when investigating an
issue or session.
The [Software Factory catalogue](DASHBOARD-STYLE-GUIDE.md#software-factory-dashboard)
serves synthetic examples at `/design-system`. The original catalogue is at
`/legacy/design-system`. Both require a loopback endpoint and the in-memory
tracker. The preview
uses local fixture state and runs without Telegram.
