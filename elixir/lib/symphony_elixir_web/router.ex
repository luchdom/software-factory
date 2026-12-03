# Modified for Software Factory.

defmodule SymphonyElixirWeb.Router do
  @moduledoc """
  Router for Symphony's observability dashboard and API.
  """

  use Phoenix.Router
  import Phoenix.LiveView.Router

  alias SymphonyElixir.Config
  alias SymphonyElixirWeb.Endpoint

  pipeline :setup_guard do
    plug(:protect_setup)
  end

  pipeline :browser do
    plug(:protect_setup)
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {SymphonyElixirWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
  end

  pipeline :factory do
    plug(:put_root_layout, html: {SymphonyElixirWeb.Layouts, :factory_root})
  end

  pipeline :design_system do
    plug(:require_preview)
  end

  scope "/", SymphonyElixirWeb do
    get("/api/v1/workflow-readiness", ObservabilityApiController, :workflow_readiness)
    get("/assets/factory/:version/:file", StaticAssetController, :factory)
    get("/dashboard.css", StaticAssetController, :dashboard_css)
    get("/favicon.png", StaticAssetController, :favicon)
    get("/vendor/phoenix_html/phoenix_html.js", StaticAssetController, :phoenix_html_js)
    get("/vendor/phoenix/phoenix.js", StaticAssetController, :phoenix_js)
    get("/vendor/phoenix_live_view/phoenix_live_view.js", StaticAssetController, :phoenix_live_view_js)
  end

  scope "/", SymphonyElixirWeb do
    pipe_through(:browser)

    live("/legacy", DashboardLive, :index)
  end

  scope "/", SymphonyElixirWeb do
    pipe_through([:design_system, :browser])

    live("/legacy/design-system", DesignSystemLive, :index)
  end

  scope "/", SymphonyElixirWeb do
    pipe_through([:browser, :factory])

    live_session :factory_dashboard do
      live("/", FactoryLive, :workflow)
      live("/board", FactoryLive, :board)
      live("/agents", FactoryLive, :agents)
      live("/analytics", FactoryLive, :analytics)
      live("/events", FactoryLive, :events)
      live("/settings", FactoryLive, :settings)

      live("/factory", FactoryLive, :workflow)
      live("/factory/board", FactoryLive, :board)
      live("/factory/agents", FactoryLive, :agents)
      live("/factory/analytics", FactoryLive, :analytics)
      live("/factory/events", FactoryLive, :events)
      live("/factory/settings", FactoryLive, :settings)
    end
  end

  scope "/", SymphonyElixirWeb do
    pipe_through([:design_system, :browser, :factory])

    live("/design-system", FactoryCatalogueLive, :index)
    live("/factory/design-system", FactoryCatalogueLive, :index)
  end

  scope "/", SymphonyElixirWeb do
    pipe_through(:setup_guard)
    get("/api/v1/state", ObservabilityApiController, :state)

    match(:*, "/", ObservabilityApiController, :method_not_allowed)
    match(:*, "/api/v1/state", ObservabilityApiController, :method_not_allowed)
    post("/api/v1/refresh", ObservabilityApiController, :refresh)
    match(:*, "/api/v1/refresh", ObservabilityApiController, :method_not_allowed)
    get("/api/v1/:issue_identifier", ObservabilityApiController, :issue)
    match(:*, "/api/v1/:issue_identifier", ObservabilityApiController, :method_not_allowed)
    get("/api/operator/v1/status", OperatorApiController, :status, log: false)
    get("/api/operator/v1/coordinator/next", OperatorApiController, :coordinator, log: false)
    post("/api/operator/v1/coordinator/next", OperatorApiController, :coordinator, log: false)
    post("/api/operator/v1/operations", OperatorApiController, :create, log: false)
    get("/api/operator/v1/operations/:id", OperatorApiController, :show, log: false)
    match(:*, "/api/operator/v1/*path", OperatorApiController, :not_found, log: false)
    match(:*, "/*path", ObservabilityApiController, :not_found)
  end

  defp protect_setup(conn, _opts) do
    if SymphonyElixir.Project.setup?() and conn.request_path not in ["/", "/factory", "/settings", "/factory/settings"] do
      if String.starts_with?(conn.request_path, "/api/") do
        body = %{error: "Project workflow setup required", project_id: SymphonyElixir.Project.current()["id"], settings_url: "/settings?tab=workflow"}
        conn |> put_resp_content_type("application/json") |> send_resp(503, Jason.encode!(body)) |> halt()
      else
        conn |> Phoenix.Controller.redirect(to: "/settings?tab=workflow") |> halt()
      end
    else
      conn
    end
  end

  defp require_preview(conn, _opts) do
    if Endpoint.config(:operator_controls_enabled) == true and Config.settings!().tracker.kind == "memory" do
      conn
    else
      conn |> send_resp(404, "Not Found") |> halt()
    end
  end
end
