# Modified for Software Factory.

defmodule SymphonyElixirWeb.StaticAssets do
  @moduledoc false

  @dashboard_css_path Path.expand("../../priv/static/dashboard.css", __DIR__)
  @factory_path Path.expand("../../../dashboard-template", __DIR__)
  @factory_css_path Path.join(@factory_path, "factory.css")
  @factory_drawer_path Path.join(@factory_path, "issue-drawer.css")
  @factory_overrides_path Path.expand("../../priv/static/factory.css", __DIR__)
  @factory_js_path Path.expand("../../priv/static/factory.js", __DIR__)
  @factory_settings_scripts Enum.map(~w(workflow.js components.js manager-ui.js manager.js), &Path.join(@factory_path, &1))
  @favicon_path Path.expand("../../priv/static/favicon.png", __DIR__)
  @phoenix_html_js_path Application.app_dir(:phoenix_html, "priv/static/phoenix_html.js")
  @phoenix_js_path Application.app_dir(:phoenix, "priv/static/phoenix.js")
  @phoenix_live_view_js_path Application.app_dir(:phoenix_live_view, "priv/static/phoenix_live_view.js")

  @external_resource @factory_css_path
  @external_resource @factory_drawer_path
  @external_resource @factory_overrides_path
  @external_resource @factory_js_path
  for path <- @factory_settings_scripts, do: @external_resource(path)
  @external_resource @dashboard_css_path
  @external_resource @favicon_path
  @external_resource @phoenix_html_js_path
  @external_resource @phoenix_js_path
  @external_resource @phoenix_live_view_js_path

  @dashboard_css File.read!(@dashboard_css_path)
  @dashboard_css_digest :crypto.hash(:sha256, @dashboard_css)
                        |> Base.encode16(case: :lower)
                        |> binary_part(0, 12)
  @favicon File.read!(@favicon_path)
  @favicon_digest :crypto.hash(:sha256, @favicon)
                  |> Base.encode16(case: :lower)
                  |> binary_part(0, 12)
  @phoenix_html_js File.read!(@phoenix_html_js_path)
  @phoenix_js File.read!(@phoenix_js_path)
  @phoenix_live_view_js File.read!(@phoenix_live_view_js_path)

  @factory_css Enum.map_join([@factory_css_path, @factory_drawer_path, @factory_overrides_path], "\n", &File.read!/1)
               |> String.replace("#dialog-body", ".dialog-body")
  @factory_js Enum.map_join(@factory_settings_scripts ++ [@factory_js_path], "\n", &File.read!/1)
  @factory_digest :crypto.hash(:sha256, [@factory_css, @factory_js])
                  |> Base.encode16(case: :lower)
                  |> binary_part(0, 16)

  @factory_asset_root "/assets/factory/#{@factory_digest}"
  @assets %{
    "#{@factory_asset_root}/factory.css" => {"text/css", @factory_css},
    "#{@factory_asset_root}/factory.js" => {"application/javascript", @factory_js},
    "/dashboard.css" => {"text/css", @dashboard_css},
    "/favicon.png" => {"image/png", @favicon},
    "/vendor/phoenix_html/phoenix_html.js" => {"application/javascript", @phoenix_html_js},
    "/vendor/phoenix/phoenix.js" => {"application/javascript", @phoenix_js},
    "/vendor/phoenix_live_view/phoenix_live_view.js" => {"application/javascript", @phoenix_live_view_js}
  }

  @spec dashboard_css_url() :: String.t()
  def dashboard_css_url, do: "/dashboard.css?v=#{@dashboard_css_digest}"

  @spec factory_css_url() :: String.t()
  def factory_css_url, do: "#{@factory_asset_root}/factory.css"

  @spec factory_js_url() :: String.t()
  def factory_js_url, do: "#{@factory_asset_root}/factory.js"

  @spec favicon_url() :: String.t()
  def favicon_url, do: "/favicon.png?v=#{@favicon_digest}"

  @spec fetch(String.t()) :: {:ok, String.t(), binary()} | :error
  def fetch(path) when is_binary(path) do
    case Map.fetch(@assets, path) do
      {:ok, {content_type, body}} -> {:ok, content_type, body}
      :error -> :error
    end
  end
end
