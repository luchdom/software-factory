# Symphony dashboard style guide

**Scope** covers the Symphony operator dashboard and its local component
catalogue in this checkout.

The dashboard helps one operator find an issue that needs attention, read the
saved checkpoint, and act on the latest evidence. The project board is
the reference view. The operator guide covers what each action does.
[Operator dashboard guide](OPERATOR-DASHBOARD.md)

The original dashboard follows Minimal Dashboard. Use its compact header, white
status cards, green selection, and dark feature card. Use the selected issue
and its next action as the feature content. The Board, issue table, and detail
pane borrow from the vendor's demo pages.
[Minimal preview](https://mui.com/store/previews/minimal-dashboard/)

## Software Factory dashboard

The [Workflow dashboard](http://127.0.0.1:4001/) uses Phoenix LiveView.
Its masthead links to Board, Agents, Analytics and Event log. Open Settings
with the gear. Use **Legacy dashboard** in the footer for the original
operator screen in the same runtime.

Standalone workflows configured with a supported tracker other than Linear
open the [legacy diagnostics](http://127.0.0.1:4001/legacy). The live sessions
and counters come from the same runtime. The canonical root and Factory
aliases redirect there for these trackers.

The [frozen template](../dashboard-template/README.md#production-design-reference)
owns the light workspace, panel geometry, portraits and responsive layout.
The new document layout loads a versioned set containing the template
styles, the shared CSS role portraits, and the LiveView styles and hooks.
Phoenix renders the live data and forms in the
[shared components](../elixir/lib/symphony_elixir_web/components/factory_components.ex).
Both renderers use the same runtime and operator state.

| Component | Rules |
| --- | --- |
| Workflow | Use the three-column numbered stage map. Stack the map, agent rail and inspector at 750 px and below. Show the outcome and time for each occurrence. Keep the reason and next action visible for blocked, failed and interrupted work. Link to saved issue evidence when available. Keep owner and agent waits separate from the stage result. |
| Agents | Show the bound coordinator and one card per verified specialist. Use the selected run's frozen definition, or the configured definition while idle, for role descriptions. Mark declared roles without an observed instance **No activity reported**. |
| Board | Show Backlog, Todo, In Progress, Blocked, In Review and Done in order, including empty lanes. Append custom states. Milestones show assigned Done counts. Keep issue, saved checkpoint and next action above the current run in the drawer. |
| Analytics | Show dated attempts and recorded Codex input and output in UTC. Distinguish incomplete coverage, dates with no data and measured zero. Use the warm delivery-pace panel with its average per observed UTC date. Keep all daily values readable in the table. |
| Event log | Default to a list at 650 px and below. Keep a table option, scoped cursors, and a readable time with the exact value in event details. |
| Settings and dialogs | Place tabs in a vertical rail on desktop and a horizontal row at 650 px and below. Use native dialogs with focus return, including direct links into a drawer. Keep live statuses and validation beside the selected action. |
| Managed settings | Use the dashboard's Settings rail for Projects, Connections, Telegram and Runtime. Keep shared Linear keys in Connections, shared pairing in Telegram, and profile workflow settings in Projects. Place the intake toggle in the dashboard header. The bootstrap view uses the same forms during setup and switching. |
| Workflow settings | Link a missing or invalid project file to Projects in managed mode and Workflow for a direct launch. Use the existing settings panel for the Linear slug ID and Backlog promotion checkbox. Display a bound board as read-only. Put validation and save feedback beside the form. |

### Update the catalogue first

Check the [standalone catalogue](../dashboard-template/catalogue.html) for the
required controls and states. Add missing components or variants there first.
Demonstrate the shared LiveView implementation in the runnable catalogue before
using it on a dashboard page. Use the same components and tokens on that page.

Group reusable button examples in a **Buttons** section. Show when to use
primary, secondary, text, icon-only, destructive, and intake actions. Include
hover, keyboard focus, busy, and disabled states where they apply.

Use the [Configuration examples](../dashboard-template/catalogue.html#config)
for Settings layout, button hierarchy, spacing, and focus. Use one primary per
group of related actions. Pair it with a secondary of the same family.

| Family | Shape and spacing | Use |
| --- | --- | --- |
| `.button-dashboard` | Pill, at least 48 px high with 24 px horizontal padding | Prominent actions on a view, such as Add project. Use a light gray secondary or add `.button-primary` for charcoal. |
| `.button-form` | 8 px corners, at least 44 px high with 20 px horizontal padding | Save, Validate, Cancel and other form controls. Use an outlined secondary or add `.button-primary` for charcoal. |

Place busy and disabled examples beside the normal controls. Verify native
keyboard focus in both families. Intake, destructive, text and icon controls
use their established variants.

The **Projects** form keeps repository inspection, Linear validation and
review on one page. Use the secondary form button for Validate and the
primary form button for Save. Show the checked project name beneath its URL
or slug field. Keep Save, Activate and Resume intake distinct. Show the current
project and blocking issue in the switch state. Under **Connections**, use
**Edit** next to a saved name and **Save name** to confirm. Show the
masked Linear API key field when adding a connection and clear it after Save.

Open the [LiveView design system](http://127.0.0.1:4001/design-system)
using the fixture and startup command under [Working design system](#working-design-system).
The catalogue shows the real stage, specialist, request, drawer and analytics
components with labelled example data. Switch **Example state** to inspect
loading, idle, populated and stale views. Open the numbered and written
requests to check keyboard focus, validation, and the saved-answer state.
Check the 7- and 14-date chart and breakdown with the period selector.
Under **Workflow settings**, switch **Example state** between **Empty** and
**Populated** to create or edit fixture settings. **Stale** shows the invalid
file alert. **Loading** keeps the form read-only. The
[same components](../elixir/lib/symphony_elixir_web/components/factory_settings.ex)
render the dashboard's Workflow tab and setup action.

The owner reply form keeps its draft in the current browser tab. Reloading or
reconnecting restores it for the same authorized workspace and request
revision. Saving the reply, matching a newer revision, or leaving that
runtime scope removes the old draft. The Telegram token field clears on
submission.

Compare both implementations at 1440 × 840, 650 × 840 and 390 × 840 using
equivalent states. Check mobile overflow, keyboard order, Escape and focus
return, and explicit feedback during reconnect. Use the standalone replay
for the visual reference and the packaged LiveView for runtime verification.

## Layout and hierarchy

This section and the following legacy component rules apply to the original
dashboard.

- Use the configured project name in the existing page heading and allow it to wrap.
- Show **Awaiting review** for finished local runs. Keep the saved changes and session history available.
- Keep the host verification action visible when a project has no command. Disable it and explain how to enable it.
- Lead with the project name, connection state, and intake control. Keep
  **Resume intake** separate from **Return to Todo**.
- Show attention, running, and retry counts in small cards with a clear number
  and an icon. Give Telegram connection and setup a disclosure beside them.
- Default to **Needs attention**, including held issues. **All issues** shows
  a searchable table. **Board** groups the same issues by Linear status.
  Keep the selected issue when it still belongs to the active view.
- Keep the same full-width Issues panel and view controls across all three
  views. Give empty, loading, table, and Board content the full panel width.
  Let the panel height follow its content.
- When Needs attention has issues, use a 280–320 px list and a flexible
  detail pane at 900 px and above. Use a labeled issue picker below 900 px.
  The page is at most 1280 px wide.
- Put the issue title and Linear state above the saved blocker and the current
  browser test result. Use the dark feature card for the checkpoint and its
  next action. Group the workpad, receipt output, instructions, and artifacts
  in disclosures.
- Open a right-side details pane from the table and Board. The pane uses the
  full width on small screens. Keep keyboard focus in it while it is open.
  Close it with Escape or **Close details** and return focus to the issue.
- Show completed issues beside the Issues heading. The **Milestones** disclosure
  uses real Linear milestone membership and issue states: `N of M assigned
  issues done`. Exclude canceled and duplicate issues from the denominator.
  Report unassigned work separately. Never infer completion from elapsed time,
  token use, a finished agent run, or text mentioning a completed check.
- Place Milestones below the Issues panel in every view so switching views
  keeps the controls in place. Keep visual order and keyboard order aligned.
- While Backlog review is running or has failed, replace the utility row's
  Linear timestamp with a quiet status button that opens the review details.
  Keep the timestamp in Milestones and keep Running limited to issue runs.
- Keep the full saved next action in **Blocker details** or **Checkpoint
  details**. Desktop may show a short first sentence above the action; omit
  this duplicate summary on phones. For terminal issues, hide current-action
  instructions and stale stage labels. Preserve their exact history in Workpad.
- Keep the selected issue's milestone near its title. Put **Session history**
  before raw evidence in the details pane. Preserve the selected run, event
  filter, loaded events, and expanded event details during live updates.
- Keep rate limits, session tables, token counts, and retry details in
  **Runtime diagnostics**. Let wide tables scroll within their section.

## Tokens

Apply colors by purpose and reserve status colors for explicit state labels.
The dashboard uses a light theme. Resolve token values in the
[dashboard stylesheet](../elixir/priv/static/dashboard.css).

| Purpose | Token | Value |
| --- | --- | --- |
| Canvas and surfaces | `--canvas`, `--surface`, `--subdued` | `#F8FAF9`, `#FFFFFF`, `#F3F4F6` |
| Text | `--ink`, `--muted` | `#1C252E`, `#596273` |
| Borders and fields | `--divider`, `--outline` | `#E1E7E4`, `#788291` |
| Primary action | `--action`, `--action-hover`, `--action-pressed` | `#087856`, `#066348`, `#054D38` |
| Action text | `--on-action` | `#FFFFFF` |
| Positive and selected | `--positive-ink`, `--positive-bg` | `#0F513F`, `#E8FAF4` |
| Attention and paused | `--attention-ink`, `--attention-bg` | `#92400E`, `#FFF7E6` |
| Failure and stop | `--danger-ink`, `--danger-bg` | `#B42318`, `#FEF3F2` |
| Running and feedback | `--info-ink`, `--info-bg` | `#234B85`, `#EDF3FF` |
| Keyboard focus | `--focus` | `#2563EB` |
| Feature card | `--feature`, `--feature-ink`, `--feature-muted` | `#1C252E`, `#F7FAFC`, `#CDD5DE` |
| Feature divider | `--feature-divider` | `#61707B` |
| Feature action | `--feature-action`, `--positive-ink` | `#D8F4E7`, `#0F513F` |

Use `--font` for interface text, beginning with SF Pro Text and falling back
to system fonts. Use `--mono` for issue IDs, hashes, and output. Give counts
and times tabular numerals.

| Role | Size / line height | Weight |
| --- | --- | --- |
| Page title | 28 / 34 px | 700 |
| Issue title | 22 / 28 px | 700 |
| Section heading | 16 / 22 px | 650 |
| Body and controls | 14 / 21 px | 400 or 600 |
| Metadata and badges | 12 / 16 px | 400 or 600 |

Use the 4, 8, 12, 16, 24, and 32 px spacing scale. Shared buttons and text
fields have a 44 px minimum height and an 8 px radius. Use a 12 px radius on
surfaces and a pill radius on badges. Page gutters are 24 px at desktop width,
16 px at 899 px and below, and 12 px at 520 px and below. At the narrowest
breakpoint, history filters stack and the issue picker and cards compact. Use
12 px of Issues panel padding, reduced to 8 px at 520 px and below.
[Responsive rules](../elixir/priv/static/dashboard.css)

## Components

`DashboardComponents` provides `button/1`, `badge/1`, `metric_icon/1`, and
`issue_views/1`. The issue views component renders the view controls and a
results area with an optional rail. Use native links for navigation and native
disclosures for additional context.
[Shared components](../elixir/lib/symphony_elixir_web/components/dashboard_components.ex)

| Button variant | Use |
| --- | --- |
| Primary | The next issue action, such as a required E2E check or the return confirmation |
| Secondary | Pause or resume intake, optional E2E rerun, save an instruction |
| Quiet | Refresh, copy an ID, browser alerts, open an artifact |
| Danger | Stop the current run, with its confirmation |
| Filter | Choose an issue scope, with `aria-pressed` and a count |

Use subdued fill and visible explanatory text for disabled actions. Keep the
button in place during work and change its label to reflect progress. Use a
2 px focus outline with a 2 px offset. Keep controls steady on hover and press.
Pair every colored badge with text. Distinguish **Backlog**, the current Linear
state, from **Passed**, the E2E result for the current source.

Use the neutral badge for ordinary metadata and the positive, attention,
danger, or info variant for a labeled state. Metric icons depict attention,
running, retry, and held. They use a 24-unit view box, a 1.8-unit stroke, and
render at 20 px, or 16 px at 520 px and below. The icons are decorative and
hidden from assistive technology. Keep the corresponding text label visible.

Each attention row shows the ID, title, and status. The row exposes a pressed
state, and the narrow layout uses a native select. Table and Board entries
open the same issue detail pane. Use the issue ID, title, Linear status, and
work status in table rows. Let the table and Board scroll within their own
regions. Use visible field labels and put errors next to the action.
Use native inputs, selects, and checkboxes in the operator forms. Link guard
messages with `aria-describedby`.
[Operator panel](../elixir/lib/symphony_elixir_web/components/operator_panel.ex)

Board lanes follow Backlog, Todo, In Progress, Blocked, In Review, and Done,
followed by any custom states. Use intrinsic card heights inside each scrolling
lane so titles stay visible. Put the saved checkpoint and assigned milestone
below the title. Use separate buttons for opening details, moving a Backlog
issue to Todo and reviewing a current owner request. A card grouped by a
runtime blocker shows its current Linear status. Announce move results in the
board's status region.

Session history uses labeled native **Run** and **Event type** selects. Show
the newest events first, starting with 50, and use **Load older events** to
extend the visible history. Each event has a local timestamp, category, actual
summary, and an optional Details disclosure. Use monospace for commands and
identifiers, ordinary body text for agent messages, and wrapped text for both.
Show errors and retention limits explicitly. A completed run is distinct from a
Done issue. Older sessions that were never captured must not appear as empty
successful runs. Private reasoning and raw tool output are outside this view.

## State and verification

- Preserve the selected issue, open details pane, and expanded disclosures
  during background updates and **Refresh board**. Give disclosures stable,
  issue-specific IDs and preserve their native `open` attribute with
  `Phoenix.LiveView.JS.ignore_attributes/1`. Keep their contents live.
- Show a loading message until the first Linear response. On failure, keep the
  last checkpoint visible with a stale-data message.
- Use explicit empty feedback for an empty queue or a search with zero
  matches. Announce operation results through the panel's status and alert
  elements.
- Show the saved blocker separately from the live result. A failed or stale
  required receipt directs the operator to host E2E. A fresh pass makes the
  return form available when intake is paused and the runtime is idle.
- Keep the full fingerprint and logs under **Verification output**. Long
  titles, paths, and hashes wrap within their pane.
- Check the dashboard at 1440, 650, and 390 px. At each width the default
  issue's title, blocker, and receipt should be visible without scrolling at
  840 px height. Verify search, the Board counts, the detail pane, and
  keyboard focus. Check empty, stale, held, running, and failed states before
  changing these components.

The [dashboard tests](../elixir/test/symphony_elixir/extensions_test.exs)
exercise LiveView navigation, refreshed evidence, and history with controlled
fixtures. The [browser hooks](../elixir/lib/symphony_elixir_web/components/layouts.ex)
own drawer focus, Escape handling, and browser-local timestamps. Use a rendered
browser to verify keyboard focus, contrast, and the target viewport checks.

## Working design system

Both LiveView catalogues require a loopback endpoint with the in-memory
tracker. See [Software Factory dashboard](#software-factory-dashboard) for
its catalogue and component map.

The [original component catalogue](../elixir/lib/symphony_elixir_web/live/design_system_live.ex)
shows the legacy issue views. It uses the
[legacy stylesheet](../elixir/priv/static/dashboard.css) and
[legacy controls](../elixir/lib/symphony_elixir_web/components/dashboard_components.ex).

| Demonstration | Browser check |
| --- | --- |
| Issue view controls and statuses | Click and keyboard-activate each view. Check the selected state, count, and alignment. |
| Issue layouts | Change **Example state** to see empty, loading, populated, and stale content. Select a long-title issue from the rail or the narrow-screen picker. |
| Table, Board, and details | Open a sample issue and close it with Escape. Verify that focus returns to its row or card. |

From `elixir/`, run the catalogue with the
[in-memory fixture](../elixir/test/fixtures/design_system_workflow.md):

```sh
mise exec -- mix build
preview_dir=$(mktemp -d)
SYMPHONY_DESIGN_SYSTEM_WORKSPACE="$preview_dir/workspace" mise exec -- ./bin/symphony \
  --port 4001 --logs-root "$preview_dir/logs" \
  --i-understand-that-this-will-be-running-without-the-usual-guardrails \
  ./test/fixtures/design_system_workflow.md
```

Open [the original catalogue](http://127.0.0.1:4001/legacy/design-system). The fixture
disables dispatch and uses temporary state and logs.

## Standalone Software Factory template

The [vanilla dashboard](../dashboard-template/index.html) opens on the real-time
workflow view. Its compact map shows ordered steps. The side panel shows
agents and their current status. A request identifies who owes the next reply
while the issue stays in its current stage. Place the human decision action
beside the question. Show each numbered choice with its full consequence and
mark the recommended option. Written questions use a labeled field. The
agent inspector, runtime diagnostics and recent activity follow the map.
Token charts belong to Analytics. The light workspace uses
white robot heads with LED expressions, a dark navigation selection and small
color accents for handoffs and data series. Each agent status has a text label.
The replay supports pause, stepping and reduced motion. The separate header
button previews intake pause and resume. The settings gear opens a tabbed
configuration preview. Board cards open a right-hand issue drawer that fills
the screen on a phone. Keep the checkpoint and next action above current run
controls. Place prior sessions, dependencies, host E2E evidence, instructions,
changes and the workpad in disclosures. The close control stays visible while
the evidence scrolls. The [issue examples](../dashboard-template/README.md#issue-details)
demonstrate a running issue, saved work and the effects of stopping a sample run.

Open the [standalone Design System](../dashboard-template/catalogue.html) to
inspect the components using sample data. The
[component map](../dashboard-template/README.md#design-system) links to
foundations, navigation, the agent workflow, charts, tables, milestones,
feedback and settings. Start the [local preview server](../dashboard-template/README.md#connect-to-symphony)
to open the [Design System](http://127.0.0.1:4173/design-system) or the
[live dashboard](http://127.0.0.1:4173/?source=live) on loopback.
