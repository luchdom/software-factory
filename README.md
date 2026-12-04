# Software Factory

<!-- Modified for Software Factory. -->

Software Factory runs Codex delivery workflows for Linear issues. Use the
local dashboard to follow the work, answer questions, and review the changes.
It builds on
[OpenAI Symphony](https://github.com/openai/symphony).

<picture>
  <source media="(max-width: 640px)" srcset="docs/images/software-factory-overview-mobile.webp">
  <img src="docs/images/software-factory-overview.webp" alt="A warehouse routing issue waits for a decision. Callouts explain agent states, Telegram replies, in-app review, and run analytics.">
</picture>

*The dashboard shows a fictional inventory project.* [View the full dashboard screenshot](docs/images/software-factory.png).

## Features

- **Linear project setup.** Connect a local Git checkout to an existing Linear
  project in the project manager. Validate its workflow states and choose whether
  eligible Backlog issues can move to Todo automatically.
- **Workflow view.** Follow an issue through planning, implementation, verification,
  and review. Select a stage to see what happened, why it stopped, and what comes next.
- **Agent activity.** See which specialist is working and who is waiting for a reply.
  Open a saved session or search the event log to revisit a handoff.
- **In-app decisions.** Read the coordinator's question and any recommendation, then
  choose an option or write a reply when requested. The dashboard and Telegram
  use the first accepted answer.
- **Telegram bot.** Get blocker alerts, answer questions, and use `/progress`
  for a status update in a paired private chat. When Software Factory handles the merge,
  the bot sends the pull request link after Linear confirms the issue is Done.
  [Pair the bot](docs/OPERATOR-DASHBOARD.md#pair-telegram).
- **Review and verification.** Run configured build and browser checks on the host
  and inspect the results alongside the saved changes. For local delivery, queue
  another run with feedback on the same Git worktree.
  [Review local work](docs/OPERATOR-DASHBOARD.md#review-local-project-work).
- **Linear board and milestones.** Track completed issues by milestone, inspect
  dependencies and blockers, and move eligible Backlog issues to Todo.
- **Project and run controls.** Switch between configured projects. The native scheduler
  picks the next eligible Todo by priority. Pause new work while the current run
  finishes, or stop it and keep its workspace for review.
- **Analytics.** Compare input and output tokens, run outcomes, and median runtime
  over 7 or 14 UTC days. The daily breakdown marks gaps in the recorded data.

## Try the dashboard

Run the preview with Node.js 20 or later.

```sh
node dashboard-template/serve.mjs
```

Open [the dashboard](http://127.0.0.1:4173/) or its
[design system](http://127.0.0.1:4173/design-system). Step through the workflow
or open an issue on the Board. To try the decision shown above, open the
[warehouse routing example](http://127.0.0.1:4173/?example=your-input) and
select **Review decision**. The replay runs locally without a tracker account
or a Codex session. You can also open [the HTML file](dashboard-template/index.html)
directly. The replay's Settings screen previews General, Telegram, and Runtime.
The design system includes a [sample project setup form](http://127.0.0.1:4173/catalogue.html#config).
To connect your own Linear project, [start the project manager](#run-a-project).

## Run a project

The [direct workflow](elixir/README.md#run) runs the Symphony service with a
configured tracker and Codex. For managed projects, install a compatible
Goal to Delivery registry on the host before taking work through the shared
profile workflow.

Install the pinned Elixir and Erlang tools with [mise](https://mise.jdx.dev/).
Use Python 3.11 or later to start the project manager.

```sh
(cd elixir && mise install && mise exec -- mix setup && mise exec -- mix build)
python3 -B scripts/symphony_manager.py serve
```

Open [Settings → Projects](http://127.0.0.1:4200/settings?tab=projects) and choose
**Add project**. Inspect your primary Git checkout. Choose a saved Linear
connection or add one under **Connections**, then validate the project URL or
slug. Review the Backlog promotion setting and choose **Save project**. Select
**Activate** on the saved project. When you are ready for Software Factory to
pick up issues, choose **Resume intake**.

<picture>
  <source media="(max-width: 640px)" srcset="docs/images/linear-project-setup-mobile.webp">
  <img src="docs/images/linear-project-setup.webp" alt="Settings → Projects showing the inspected Git checkout, the validated Inventory project and its Linear workflow states, and the optional Backlog promotion checkbox.">
</picture>

*These form details come from the project manager with a sample Git checkout and simulated Linear data.*

See the [setup guide](docs/PROJECT-PROFILES.md#set-up-profiles-in-the-dashboard)
and [example profile](profiles/inventory.example.json) for credentials and
delivery settings. Keep the dashboard on loopback and project credentials outside Git.

## Documentation

- [Operator dashboard](docs/OPERATOR-DASHBOARD.md)
- [Standalone replay and runtime connection](dashboard-template/README.md)
- [Runtime architecture](docs/ARCHITECTURE.md)
- [Elixir setup and checks](elixir/README.md)

## License

Software Factory includes modified source from OpenAI Symphony under the
[Apache License 2.0](LICENSE). See the upstream copyright and attribution in
[NOTICE](NOTICE).
