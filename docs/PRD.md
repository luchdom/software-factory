# Product requirements

Symphony shows delivery for a selected code repository and Linear project.
The project profile names the service that picks up issues and its completion
boundary. The owner can see the current issue, responsible role, next action
and delivery evidence. Profiles can use Symphony for intake or an explicitly configured external controller.
[Project profiles](PROJECT-PROFILES.md)

## Product and users

Symphony runs issue delivery on a trusted host. It lets the
project owner track progress and resolve blockers from a browser on that Mac or
from the paired private Telegram chat. Delivery specialists use the Linear
issue, the shared Workpad checkpoint, and a dedicated issue checkout to resume
their work. [Upstream problem statement](../SPEC.md#1-problem-statement) ·
[Operator guide](OPERATOR-DASHBOARD.md)

An issue can stop for a product decision, a dependency, or a check that needs
the host Mac. The owner needs the current blocker, the next action, and the
evidence for that action even after the worker has exited.
[Saved checkpoints and controls](OPERATOR-DASHBOARD.md#control-intake-and-a-run)

## Goal and success

Deliver a ready issue through its applicable gates and preserve the evidence the
owner needs to resume. For a project profile, each issue has one verified Git
worktree and one registered artifact folder in the target repository.
Working-tree delivery ends with verified local changes. Merge delivery
finishes when the approved change reaches the configured remote branch and
the tracker confirms completion. For native merge delivery, the owner receives the issue and merged PR in the paired Telegram chat. The next issue starts from the updated remote base. A restart preserves the issue’s records.

| Measure | Functional target | How to verify |
| --- | --- | --- |
| POS delivery through merge | Each issue marked Done has verification evidence and a confirmed merge into the configured branch. | Compare the Linear issue and host checks with the merged PR and remote target. |
| Intake | The native scheduler uses rules to select one eligible issue before starting its Workflow Coordinator. Idle ticks start zero agents. Paused intake allows it to finish and prevents new pickup and promotion. Stopping an issue holds that specific run. | Compare the project and run IDs before and after pause, stop and resume in the controller and dashboard. |
| Recovery | A host-gated issue requires a pass on the current checkout. A structured question has one verified owner answer. | Test failed and stale receipts, duplicate taps, and interrupted writes with controlled fixtures. |
| Milestone progress | Counts match the assigned Linear issues and their completion states, excluding canceled and duplicate issues. | Compare rendered counts with representative milestone assignments and states. |

These are acceptance targets from the [shared workflow and launcher](PROJECT-PROFILES.md)
and the [operator controls](OPERATOR-DASHBOARD.md). The
[runtime tests](../elixir/test/symphony_elixir/) exercise local behavior.
A live delivery run requires a separate check of the tracker, worker, and PR.

## Core journeys and acceptance

| Journey | Observable acceptance | Evidence |
| --- | --- | --- |
| Set up a project | The dashboard Settings gear opens Projects, Linear connections, shared Telegram pairing and runtime details. Projects inspects the primary Git checkout, checks Linear access and shows the verified project name. Save registers the profile and creates missing product settings. The operator approves proposed ignore repairs before Save. | [Project setup](PROJECT-PROFILES.md#set-up-profiles-in-the-dashboard) |
| Switch projects or intake owners | At most one managed project admits work. The manager validates the destination, waits for the current owner to finish its work, and shows the blocking issue when known. The destination starts paused. | [Managed intake](OPERATOR-DASHBOARD.md#switch-projects-and-control-intake) |
| Start or resume work | Dispatch selects eligible work under the project workflow. The worker uses an issue checkout under the workspace root and records its checkpoint. A terminal issue leaves the active queue. | [Runtime flow](ARCHITECTURE.md#dispatch-and-recovery) |
| Select one issue in native Software Factory mode | The operator can preview the highest-priority unblocked Todo while paused. A manual pickup and the configured timer use the same rules and wait for the current assignment. | [Native coordinator](PROJECT-PROFILES.md#run-the-native-coordinator) |
| Review an idle queue | The operator can switch Backlog promotion in the project profile or in standalone **Settings → Workflow**. A missing or invalid `.ai/workflow.json` blocks new pickup. With promotion on and no eligible Todo, the native scheduler ranks unblocked Backlog issues and rechecks before moving one to Todo. | [Project intake settings](PROJECT-PROFILES.md#set-backlog-promotion-in-the-product) |
| Follow a run | Workflow shows the coordinator and verified specialists. Each reported stage can explain why it failed or was blocked and what to do next. Older runs can point to the issue's saved evidence. A wait identifies who owes a response. | [Workflow reporting](../workflows/WORKFLOW.md#report-delivery-as-you-work) · [Dashboard style guide](DASHBOARD-STYLE-GUIDE.md) |
| Verify a trusted project | Entering the configured stage runs its fixed checks on the operator's Mac. A missing prerequisite identifies the action needed from the owner. Test failures retain their own result. | [Trusted project verification](PROJECT-PROFILES.md#run-verification-on-the-host) |
| Inspect an issue | Board shows issues by state and milestone. Selecting an issue opens its checkpoint, next action, saved instructions, changes, dependencies, verification and run history. A failed refresh keeps the last successful evidence visible with its age. | [Operator guide](OPERATOR-DASHBOARD.md) |
| Queue an issue or inspect a blocker | An eligible Backlog card offers Move to Todo and shows the result after Linear confirms it. The Blocked lane shows Linear and current runtime blockers. A pending Symphony decision opens its existing answer form. | [Board controls](OPERATOR-DASHBOARD.md#queue-an-issue-from-the-board) |
| Compare daily activity | Analytics shows recorded token use and run outcomes over 7 or 14 UTC dates. The owner can identify dates with full, partial or missing observations. Daily history survives a restart and the eviction of older sessions from the issue drawer. | [Token accounting](../elixir/docs/token_accounting.md) |
| Intervene on the Mac | Pause preserves ongoing work. A confirmed stop retains the issue checkout and places the issue on hold. An idle, paused operator can review return to Todo against the latest checkpoint and required host receipt. Resume intake is a separate action. | [Intake controls](OPERATOR-DASHBOARD.md#control-intake-and-a-run) · [Host verification](OPERATOR-DASHBOARD.md#verify-chromium-on-the-mac) |
| Answer a question | The browser and paired Telegram chat show the same question, choices, descriptions and recommendation. Both accept a written reply when the request allows it. One answer wins across channels. The owner can see when Symphony saved the answer and when the coordinator acknowledged it. For a legacy Workpad question, the owner can see which tracker updates the receipt confirms. | [Owner questions](OPERATOR-DASHBOARD.md#answer-owner-questions-in-telegram) |

The [dashboard style guide](DASHBOARD-STYLE-GUIDE.md) defines keyboard,
responsive, and feedback requirements for the browser journeys.

An operator can share the paired bot with an external controller. A button tap reaches the issue that asked for the decision. The receiver can collect its answers while this dashboard is stopped. [Shared bot operation](OPERATOR-DASHBOARD.md#share-the-paired-telegram-bot)

## Scope and dependencies

- A profile selects one product repository and one Linear project. Each issue
  gets a linked worktree in that repository. An externally controlled profile can opt
  into verified merge and Backlog promotion. Under a Symphony-owned profile,
  the operator can review the completed local changes and request another pass.
  [Project profiles](PROJECT-PROFILES.md)
- The dashboard serves a trusted local operator. Telegram extends that access
  to one paired private chat. The upstream adapters and SSH runner are
  runtime capabilities. Their setup and acceptance are defined separately.
  [Runtime setup](../elixir/README.md#configuration) · [Telegram pairing](OPERATOR-DASHBOARD.md#pair-telegram)
- The Workpad and Linear state supply delivery evidence. Retained run history
  covers captured sessions and reports retention limits. Earlier work is
  represented by its saved Workpad.
  [Session history](OPERATOR-DASHBOARD.md#see-outcomes-and-session-history)
