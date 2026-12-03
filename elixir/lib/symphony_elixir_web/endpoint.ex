# Modified for Software Factory.

defmodule SymphonyElixirWeb.Endpoint do
  @moduledoc """
  Phoenix endpoint for Symphony's optional observability UI and API.
  """

  use Phoenix.Endpoint, otp_app: :symphony_elixir

  @session_options [
    store: :cookie,
    key: "_symphony_elixir_key",
    signing_salt: "symphony-session"
  ]

  socket("/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options]],
    longpoll: false
  )

  @public_parsers Plug.Parsers.init(
                    parsers: [:urlencoded, :multipart, :json],
                    pass: ["*/*"],
                    json_decoder: Jason
                  )

  plug(Plug.RequestId)
  plug(:authorize_operator_request)
  plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint], log: {__MODULE__, :request_log_level, []})
  plug(:parse_public_request)
  plug(Plug.MethodOverride)
  plug(Plug.Head)
  plug(Plug.Session, @session_options)
  plug(SymphonyElixirWeb.Router)

  @doc false
  @spec request_log_level(Plug.Conn.t()) :: :info | false
  def request_log_level(%{assigns: %{operator_api_role: role}}) when role in [:read, :write], do: false
  def request_log_level(_conn), do: :info

  defp authorize_operator_request(conn, _opts), do: SymphonyElixirWeb.OperatorApiAccess.authorize(conn)

  defp parse_public_request(%{assigns: %{operator_api_role: role}} = conn, _opts) when role in [:read, :write], do: conn
  defp parse_public_request(conn, _opts), do: Plug.Parsers.call(conn, @public_parsers)
end
