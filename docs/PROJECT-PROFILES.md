# Run Symphony for a project

Use one profile for each Linear project. It selects the project's checkout,
Git origin, base branch, shared workflow and local dashboard port. It also
names the service that can pick up new work. The product's `AGENTS.md` points
agents to its architecture, design system, requirements, build and tests.
[Example profile](../profiles/inventory.example.json) ·
[Shared Software Factory workflow](../workflows/software-factory-v1.md)

## Set up profiles in the dashboard

The shared profile workflow uses the host's Goal to Delivery registry
at `$CODEX_HOME/skills/goal-to-delivery` to register issue worktrees.
Install a compatible registry before resuming project intake. The
[direct Symphony workflow](../elixir/README.md#run) has its own workspace setup.

Build the escript with the pinned tools and run the manager from the Symphony
checkout. Before switching an existing installation, pause intake, finish
active work and stop its directly launched dashboard. If an external controller owns intake,
pause it and confirm that its current assignment has finished.

```sh
(cd elixir && mise exec -- mix setup && mise exec -- mix build)
python3 -B scripts/symphony_manager.py serve
```

1. Open [Settings → Projects](http://127.0.0.1:4200/settings?tab=projects)
   for first-time setup. If a project is active, use its Settings gear and
   choose **Projects**. Select **Add project** and paste the product's primary Git
   checkout. **Inspect** checks the origin and fetched base
   branch and reads existing project settings.
2. Choose a saved Linear connection or enter its name and API key in
   **Connections**. A connection can serve every project the key can access.
   The manager saves keys in its owner-only state under
   `~/.local/state/software-factory/manager/keys/`. The browser shows connection
   names after saving. To change the label, open **Connections**, choose
   **Edit** next to the saved connection, and select **Save name**.
   Projects use the connection's stable ID to find the key.
3. Enter the Linear project URL or slug ID and select **Validate**.
   Compare the returned project name and link, and resolve any missing team
   states. After editing the draft, validate it again before saving.
4. Review the intake owner and delivery options. A new profile defaults to
   Symphony, the shared Software Factory workflow, delivery to an issue
   worktree and Backlog promotion off. Existing settings supply the starting
   values when available. Merge delivery requires explicit selection,
   configured verification and GitHub access.
5. Choose **Save project**. Symphony creates missing `.ai/workflow.json`
   in the product checkout. The editor repairs invalid settings on an
   existing profile using its registered Linear project. Symphony adds listed
   artifact and worktree ignore
   rules only after you approve the repair. When you edit a saved profile,
   the current activation keeps its owner and launch settings.
6. Choose **Activate** to open the project's dashboard with intake paused.
   Settings follows the switch to the new dashboard. Choose **Resume intake**
   in the dashboard header to start new work.

Symphony manages intake by default. If you supply a compatible external
controller, start it before activating an externally controlled profile and
pass its adapter script as `--external-adapter /absolute/path/to/adapter.py`.
The manager checks the adapter and its owner-only socket before switching.
Use the native owner for the standard setup.

The optional Telegram connection reuses an enrollment from a standalone
profile. Open **First-time setup** under **Settings → Telegram** for the pairing
and enrollment commands. The manager shows whether it can reach the shared
receiver. A saved pairing applies on the next activation. You can activate
projects while Telegram is offline.
[Shared Telegram setup](OPERATOR-DASHBOARD.md#share-the-paired-telegram-bot)

## Add a product

Copy [the example profile](../profiles/inventory.example.json) to
`profiles/inventory.json` and replace its placeholder repository and Linear
values before running the commands below.

1. Use a primary Git checkout with an `origin` remote and a base branch on that
   remote. The local primary checkout can be on a different branch. Issue
   worktrees start from the fetched base and do not include unrelated edits
   from the primary checkout.
2. Add these rules to the product's root `.gitignore`. Keep `.ai/workflow.json`
   available to Git. If work or worktree files are already tracked, inspect
   them before enabling the profile.

   ```gitignore
   /.ai/work/
   /.ai/worktrees/
   ```

3. Add a profile under `profiles/` or in a local configuration directory.
   Use a stable profile ID and repository key. All issues targeting
   the same Git repository use its existing delivery registry key.

   ```json
   {
     "id": "inventory",
     "name": "Inventory",
     "repository_key": "inventory",
     "repository": "~/dev/inventory",
     "origin": "https://github.com/example/inventory.git",
     "base_branch": "main",
     "workflow": "software-factory-v1.md",
     "port": 4822,
     "guidance": ["AGENTS.md"]
   }
   ```

   Create `.ai/workflow.json` in the primary product checkout, or start the
   dashboard and open **Settings → Workflow** to create it. Enter the slug ID
   from the end of the Linear project URL and choose whether Symphony may
   promote Backlog issues. [File format](#set-backlog-promotion-in-the-product)

   Choose a
   different loopback port for each active dashboard. A `workflow` value
   selects a Markdown prompt in Symphony's `workflows/` directory. The
   launcher generates the runtime configuration header from the profile.
   The shared workflow can declare a validated `workflow_reporting` block.
   With the supported Codex app server, each attempt freezes that stage and
   role definition. A plain Markdown workflow shows stages as **Unreported**. Use
   `guidance` for paths relative to the product worktree. If the product has a
   host browser test, set `verification` to its executable and arguments as a
   JSON array, for example `["node", "scripts/workspace.mjs", "e2e"]`.

4. Install Git, Python 3, Codex with the Goal to Delivery skill, and the
   Elixir toolchain pinned in `elixir/mise.toml`. Build the executable from
   the Symphony checkout.

   ```sh
   (cd elixir && mise exec -- mix setup && mise exec -- mix build)
   python3 -B scripts/symphony_project.py check profiles/inventory.json
   ```

5. Provide `LINEAR_API_KEY` in the launch environment or save the key in
   `~/.config/software-factory/<profile-id>/linear-api-key` with mode `0600`.
   The environment value takes precedence. Keep credentials outside Git.
   Start the process and open its loopback dashboard.

   ```sh
   python3 -B scripts/symphony_project.py start profiles/inventory.json
   ```

Use `--repository /absolute/path/to/checkout` when the same profile is used
on another machine. The expected Git origin still applies. A process uses the
workflow and host profile it loaded at startup. Restart the profile after editing
either file. The product's Backlog switch takes effect during the next queue check.
Use the same `SYMPHONY_STATE_HOME` across restarts. A host lock
prevents two profile launchers in the same OS account from polling the same
Linear project, even if their state directories or ports differ.

## Choose who owns intake and completion

The profile loader reads the named workflow for either intake owner.
The versioned Markdown defines the stages, responsible roles and instructions.
The profile sets the project's board names and delivery permissions. The loader
fingerprints the selected workflow, project identity and effective policy in
`workflow_digest`. The dashboard uses the stage and role definitions from that
same file. [Workflow source](../workflows/software-factory-v1.md)

| Profile setting | Behavior |
| --- | --- |
| `intake_owner` | Defaults to `symphony`. Choose `external` only for a compatible controller that owns selection, tracker changes and delivery. Symphony can still run the project's dashboard. |
| `poll_interval_seconds` | A Symphony-owned profile checks the queue every 30 seconds by default. Set a whole number from 1 to 3600 or pass `--every SECONDS` to `start`. |
| `delivery_policy.completion` | Defaults to `working-tree`, which ends with verified changes in the registered issue worktree. Either intake owner can use `merge` when the project explicitly opts in and configures automatic verification. |
| `delivery_policy.states` | Maps `backlog`, `todo`, `active`, `review` and `done` to five distinct team state names. If you override the mapping, supply all five. Symphony-owned intake uses the standard names shown in the shared workflow. |

### Set Backlog promotion in the product

Every project launched through a Symphony profile requires `.ai/workflow.json`
in its primary checkout. Track this file so new checkouts have the same
initial settings. The example below uses a fictional project.

```json
{
  "schemaVersion": 1,
  "repositoryKey": "inventory",
  "linear": {"projectSlug": "replace-with-project-slug"},
  "symphony": {"promoteBacklog": true}
}
```

Use the slug ID at the end of the Linear project URL. `repositoryKey` matches
the host profile's `repository_key`. A host can pin an existing registration
with `linear_project`. Once the project has started, its saved board identity
also protects it from being pointed at a different Linear project. On first
setup without a pin, Symphony verifies the slug with Linear before saving
the board identity. A typo or unavailable tracker leaves the form editable.

Open **Projects** in the manager to edit a saved profile. In a directly
launched dashboard, open the gear, then **Workflow**. Switch **Promote Backlog issues**
on to allow one eligible Backlog issue to move to Todo when the queue is
free. Switch it off for Todo-only intake. Symphony reads the file before
each new pickup and again before it promotes an issue. An assigned issue
can finish. **Pause intake** stops all new pickup.

If the file is missing or invalid, the dashboard shows **Open workflow
settings**. On first launch, the dashboard stays on the profile's usual
port while you complete setup. Save the form to start the configured
runtime once its credentials and board lock are available. If the file is
removed during a run, restoring it allows new pickup at the next check.
Restarting a previously registered project allows its assigned issue to
finish under its original board and approvals.

From the Symphony checkout, the following commands edit or check the same
file. `configure` prompts in an interactive terminal. Unattended `check`,
`next` and `pickup` exit with the Settings address when setup is needed.

```sh
python3 -B scripts/symphony_project.py configure profiles/inventory.json
python3 -B scripts/symphony_project.py check profiles/inventory.json
```

The Linear Delivery Loop owns its separate `.ai/loop.json`. The shared
worktree registry reserves that path for Git, so keep it outside ignore rules.

An externally controlled profile sends dashboard controls to the owner-only
socket at `~/.local/state/software-factory/external-controller/control.sock`.
Pause lets the current issue finish while stopping new selection and promotion.
Use **Stop current run** when you need to hold the active assignment.

Profiles that omit `workflow` still load the original Symphony
`WORKFLOW.md`. Plain prompts and reporting-only workflows keep their local
working-tree delivery behavior.

## Run the native coordinator

The Workflow Coordinator runs in Symphony's root Codex session. The Elixir scheduler selects work. The Coordinator delegates the selected issue to the delivery roles, reports their progress and handles decisions on that assignment. The same versioned workflow defines the stages and roles for both intake owners. [Coordinator instructions](../workflows/roles/workflow-coordinator.md)

For an isolated trial, build Symphony and run the sample below from the repository root. It uses a local tracker, disposable product worktrees and a simulated Codex worker.

```sh
(cd elixir && mise exec -- mix build)
python3 -B tests/project_profiles/run.py --coordinator
python3 -B tests/project_profiles/run.py --native-delivery
```

From the Software Factory checkout, start a configured native profile with
a one-minute poll interval.

```sh
python3 -B scripts/symphony_project.py start profiles/inventory.json --every 60
```

Once Symphony is running, `next` previews the choice even with intake paused. `pickup` asks the running scheduler to check once and respects the intake setting. Both commands use the project, board and workflow fingerprint. For these two commands, configure the local operator API tokens in the service and client environments. The built-in timer runs independently. [Operator API setup](OPERATOR-DASHBOARD.md#inspect-and-operate-symphony-over-local-http)

```sh
python3 -B scripts/symphony_project.py next "$native_profile"
python3 -B scripts/symphony_project.py pickup "$native_profile"
```

The scheduler waits if another issue is started, retrying, stopped or awaiting an answer. An answered request or explicit requeue can resume its own assignment. A requeue applies to the board revision you reviewed. A later change in Linear returns the issue for review or clears the requeue when the issue becomes terminal. For new work it selects an eligible Todo by Linear priority, oldest creation time, then issue identifier. Unprioritized issues come last. Incomplete dependency data prevents pickup of that candidate. The scheduler reads the board again before dispatch. With Backlog promotion enabled, the scheduler applies the same ordering to ready Backlog issues and rechecks the winner before moving it to Todo. Polling, preview and promotion consume zero model calls. Codex starts when the host assigns the issue.

With native merge enabled, the host checks the QA receipt and the QA Engineer, Staff Engineer and Product Manager approvals for the same source. It opens the PR, waits for repository checks, verifies the merged tree on the remote base, then updates Linear and reads back Done. A private Telegram message includes the issue, PR and merge commit. Pair the project's bot in Settings to receive messages. The next issue fetches the remote base before Symphony creates its worktree. An unavailable Telegram chat can catch up independently.

The host needs Git and an authenticated GitHub CLI account with ordinary write access to the registered repository. On an unprotected default branch, Symphony fast-forwards the exact approved commit and verifies that GitHub marked the PR merged. On a protected target, it uses an enabled PR merge method with the approved head and checks for an enforced, up-to-date required check. A changed base requires fresh verification.

If an older Symphony review record has no saved completion state, the Coordinator checks the issue in Linear. A completed or canceled issue releases the slot. For an open issue, use its existing review and requeue controls to continue the assignment.

## Run verification on the host

Add `automatic_verification` to a trusted Symphony project profile to run
an ordered list of checks when the coordinator enters a particular stage.
The stage ID must belong to that profile's workflow. Leaving the field out
keeps automatic host execution off.

```json
{
  "automatic_verification": {
    "stage": "qa",
    "steps": [
      {"label": "Restore dependencies", "kind": "prepare", "argv": ["npm", "run", "bootstrap"]},
      {"label": "Verify the project", "kind": "check", "argv": ["npm", "run", "verify"]}
    ]
  }
}
```

Enabling this authorizes code in the current issue worktree, including its
build scripts, tests and dependency install scripts, to run as the local
account. The profile supplies each executable and its arguments. The host
runs them in a private Git checkout that includes the registered worktree's
uncommitted source. Dependency and build output use a private environment.
The Codex worker keeps its workspace and network restrictions. Put the
profile under operator control, outside the paths an issue worker can edit.

The profile can check tool versions, restore dependencies and run the product verification command.

## Find the output of a run

| Location | Contents |
| --- | --- |
| Product main checkout, `.ai/work/<registered-folder>/` | Workflow descriptor, plan, tasks, QA results, review and handoff. The worker receives the exact folder on every run. |
| Product main checkout, `.ai/worktrees/<issue-worktree>/` | Registered Git worktree with the issue's branch, source changes, tests and product docs. Use `git worktree list` in the primary checkout to find it. |
| Private project state outside Git | Project and issue bindings, operator controls, retained session history, logs and verification receipts. Each profile has its own state. |
| Symphony, `workflows/` | Shared coordinator instructions selected by the profile. |

Symphony-owned local delivery starts eligible Todo work from the configured board.
A successful worker turn places that issue on **Awaiting review**. Linear keeps
its existing state. Opening the issue shows its saved changes and history.
**Queue another run** releases that issue for another pass. Resuming the process
reuses its registered branch and folder, including uncommitted changes. The
host records the Linear UUID even when two boards use the same issue identifier.
The installed delivery helper recognizes some team prefixes directly. For other
prefixes it allocates a local workflow record and the host binding keeps the
actual Linear identity. [Operator controls](OPERATOR-DASHBOARD.md#review-local-project-work)

If the process stops during a run, check the issue's saved changes and session
history before requesting another pass. Symphony records the dispatch before
starting Codex. This gives the operator a chance to inspect an interrupted
run even if the process could not save its final result. The same review
control can release an issue stopped from the dashboard.

The host preserves worktrees and artifacts after failures, terminal issues and
restarts. If the branch, repository, path or issue binding no longer matches,
inspect the saved registration and `git worktree list --porcelain` before
trying again. A completed working-tree delivery leaves the decision to commit,
publish or merge with the operator.

## Exercise two sample projects

From the Symphony checkout, build the escript and run the fixture. It starts
two local profiles with disposable Git repositories, a loopback tracker and a
Codex protocol test worker. Each job writes real changes and delivery records.
The fixture checks both dashboards and restarting a held issue. To inspect the
examples in a browser, add `--serve` and open the two URLs it prints.

```sh
python3 -B tests/project_profiles/run.py
```

Add `--serve --stoppable` to keep an active Transit run open for a browser
check of **Stop current run**. The default fixture tracker accepts reads only.

Use the manager fixture to check paused activation, a running issue's retry
during a switch, rejection of stale controls, and recovery after an
interrupted switch.

```sh
python3 -B tests/project_profiles/manager_runtime.py
```

### Check packaged writes and recovery

Use Python with the Playwright package and either its bundled Chromium or a
local Chromium-based browser. Install the bundled browser with
`python3 -m playwright install chromium`. Set `SYMPHONY_FIXTURE_CHROME` to
the executable path to use a local browser. The raw verification case also
uses Node.js through the runtime's fixed host check command.

```sh
python3 -B tests/project_profiles/run.py --critical-workflows
```

This mode runs two isolated profiles and a raw launcher. All tracker writes
and Telegram updates use loopback fixtures and disposable state. It checks
operator authorization, source-bound verification, exact-attempt stop and
requeue, browser and Telegram replies, and recovery after a saved provider
write loses its response. It also checks that a held request blocks retry
across worker loss and restart, and that only the authorized successor
receives the preserved answer. A trusted sample project blocks on a missing
QA prerequisite, accepts the owner's reply, and completes verification in a
private checkout. Its saved Acceptance result links to the issue evidence.
The report includes the escript digest and
opaque action and receipt IDs. Add `--keep` to inspect the disposable data.
With `--keep`, the fixture also saves workflow and request screenshots at
three viewport widths.

### Check the real Codex reporting handshake

Use Codex 0.169.0 on `PATH` with an existing local login. This check runs a
single planning issue through the normal profile launcher and the shipping
coordinator prompt. It verifies that the registered attempt entered and
completed the same Planning occurrence and that Symphony observed the native
planner's thread and parent. It also observes the same planner working again
on a follow-up and finishing its second turn. The result includes the thread
and occurrence identifiers and the tested escript digest.

```sh
python3 -B tests/project_profiles/run.py --codex-witness
```
