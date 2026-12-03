# Modified for Software Factory.

import Config

config :phoenix, :json_library, Jason
config :phoenix, :filter_parameters, ["password", "token", "pair_code"]

config :symphony_elixir, build_environment: config_env()

config :symphony_elixir, SymphonyElixirWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  render_errors: [
    formats: [html: SymphonyElixirWeb.ErrorHTML, json: SymphonyElixirWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: SymphonyElixir.PubSub,
  live_view: [signing_salt: "symphony-live-view"],
  check_origin: false,
  server: false

if config_env() == :test do
  config :symphony_elixir, SymphonyElixirWeb.Endpoint, secret_key_base: String.duplicate("s", 64)

  config :symphony_elixir,
    workflow_file_path: Path.expand("../test/fixtures/startup_workflow.md", __DIR__)
end
