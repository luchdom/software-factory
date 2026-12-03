# Software Factory

<!-- Modified for Software Factory. -->

Software Factory runs Codex delivery workflows and shows active work,
decisions, and verification in one local dashboard. It builds on
[OpenAI Symphony](https://github.com/openai/symphony).

![Software Factory workflow dashboard showing a fictional inventory project](docs/images/software-factory.png)

*The standalone demo uses fictional projects, issues, and agent activity.*

## Try the dashboard

Run the preview with Node.js 20 or later.

```sh
node dashboard-template/serve.mjs
```

Open [the dashboard](http://127.0.0.1:4173/) or its
[design system](http://127.0.0.1:4173/design-system). Step through the workflow,
answer a sample decision, or open an issue on the Board. The replay runs
locally without a tracker account or a Codex session. You can also open
[the HTML file](dashboard-template/index.html) directly.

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

Open [Settings → Projects](http://127.0.0.1:4200/settings?tab=projects) to
connect your primary Git checkout and Linear project. The manager starts
new activations with intake paused. See the [setup guide](docs/PROJECT-PROFILES.md)
for credentials, the [example profile](profiles/inventory.example.json), and
the settings that control issue pickup and delivery. Keep the dashboard
on loopback and keep project credentials outside Git.

## Documentation

- [Operator dashboard](docs/OPERATOR-DASHBOARD.md)
- [Standalone replay and runtime connection](dashboard-template/README.md)
- [Runtime architecture](docs/ARCHITECTURE.md)
- [Elixir setup and checks](elixir/README.md)

## License

Software Factory includes modified source from OpenAI Symphony under the
[Apache License 2.0](LICENSE). See the upstream copyright and attribution in
[NOTICE](NOTICE).
