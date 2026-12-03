# Software Factory

This repository owns the shared delivery workflow, project profiles, runtime and operator dashboard. Product documentation stays with each product.

## Documentation map

| Read when working on | Source |
| --- | --- |
| Shared delivery policy, profiles and safe project startup | [Shared workflow](workflows/WORKFLOW.md) and [Project profiles](docs/PROJECT-PROFILES.md) |
| Native Workflow Coordinator, issue selection and polling | [Coordinator role](workflows/roles/workflow-coordinator.md) and [Run the native coordinator](docs/PROJECT-PROFILES.md#run-the-native-coordinator) |
| Product scope, operator journeys, and acceptance | [Product requirements](docs/PRD.md) |
| Dashboard layout, styling, accessibility, or shared components | [Dashboard style guide](docs/DASHBOARD-STYLE-GUIDE.md) |
| Local UI examples | [Software Factory catalogue](docs/DASHBOARD-STYLE-GUIDE.md#software-factory-dashboard) and [legacy catalogue startup](docs/DASHBOARD-STYLE-GUIDE.md#working-design-system) |
| Standalone Software Factory template, replay, or live data | [Template and local startup](dashboard-template/README.md) and [standalone Design System](dashboard-template/README.md#design-system) |
| Runtime structure, data, authority, or dependencies | [Runtime architecture](docs/ARCHITECTURE.md) and [upstream service specification](SPEC.md) |
| Reported stages, specialist identity, or daily analytics | [Workflow observations](docs/ARCHITECTURE.md#how-the-dashboard-knows-who-is-working) and [token accounting](elixir/docs/token_accounting.md) |
| Operator controls, host browser checks, or phone approvals | [Operator dashboard guide](docs/OPERATOR-DASHBOARD.md) |
| Elixir code, config, or tests | [Scoped instructions](elixir/AGENTS.md), [runtime setup](elixir/README.md), and [reference workflow](elixir/WORKFLOW.md) |

## Working in this repository

- Keep Codex worker turns in the configured per-issue workspace. Keep each
  dashboard on loopback and credentials outside tracked files. See
  [runtime security and data ownership](docs/ARCHITECTURE.md#trust-and-data).
- Every project run through a Symphony profile requires `.ai/workflow.json`
  in its primary product checkout. Create it with the registered repository
  key, `linear.projectSlug` and a boolean `symphony.promoteBacklog`. On the
  dashboard, **Settings → Projects** creates or repairs the file in managed
  mode. A directly launched profile uses **Settings → Workflow**. Keep
  `.ai/loop.json` for the separate Linear Delivery Loop.
  [Project setup](docs/PROJECT-PROFILES.md#set-backlog-promotion-in-the-product)
- When changing delivery policy, read the [shared workflow](workflows/WORKFLOW.md)
  and the selected profile. Product rules belong to the target checkout.
- For dashboard changes, follow the [catalogue-first UI rules](docs/DASHBOARD-STYLE-GUIDE.md#update-the-catalogue-first)
  and use the shared components and tokens.
- Update the owning document when changing behavior, UI rules, or runtime
  boundaries. Use the source links to resolve discrepancies and flag open
  decisions before treating them as requirements.

## Checks

Run Elixir commands in `elixir/` with [the pinned mise tools](elixir/mise.toml).

| Task | Command | Scope |
| --- | --- | --- |
| Prepare and build | `mise exec -- mix setup` then `mise exec -- mix build` | Fetch dependencies and build the local escript |
| Exercise runtime behavior | `mise exec -- mix test` | ExUnit with the in-memory startup fixture and opt-in live tests |
| Validate a runtime change | `mise exec -- make all` | Build, format, lint, coverage, and Dialyzer |

Follow the [local test guide](elixir/README.md#testing) for provider tests
and the [project setup guide](docs/PROJECT-PROFILES.md) for live profiles. Lint changed Markdown files from the repository root.
