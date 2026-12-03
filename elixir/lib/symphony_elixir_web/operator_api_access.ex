defmodule SymphonyElixirWeb.OperatorApiAccess do
  @moduledoc false

  import Plug.Conn
  require Logger

  alias SymphonyElixir.HttpServer
  alias SymphonyElixirWeb.Endpoint

  @local_hosts ["127.0.0.1", "localhost", "::1", "[::1]"]
  @local_ips [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]
  @parsers Plug.Parsers.init(parsers: [:json], pass: [], length: 16_384, query_string_length: 1024, json_decoder: Jason)

  @spec authorize(Plug.Conn.t()) :: Plug.Conn.t()
  def authorize(%{path_info: ["api", "operator", "v1" | _]} = conn) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with true <- HttpServer.operator_api_enabled?() and Endpoint.config(:operator_controls_enabled) == true,
         :ok <- local_request(conn),
         {:ok, role} <- bearer_role(conn),
         :ok <- grant(conn.method, role) do
      conn
      |> delete_req_header("authorization")
      |> assign(:operator_api_role, role)
      |> parse()
    else
      false -> reject(conn, 404, :operator_api_disabled)
      {:error, status, code} -> reject(conn, status, code)
    end
  end

  def authorize(conn), do: conn

  defp local_request(%{host: host, remote_ip: ip}) when host in @local_hosts and ip in @local_ips, do: :ok
  defp local_request(_conn), do: {:error, 403, :loopback_required}

  defp bearer_role(conn) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         role when role in [:read, :write] <- HttpServer.operator_api_role(token) do
      {:ok, role}
    else
      _ -> {:error, 401, :unauthorized}
    end
  end

  defp grant(method, _role) when method in ["GET", "HEAD"], do: :ok
  defp grant("POST", :write), do: :ok
  defp grant("POST", :read), do: {:error, 403, :write_required}
  defp grant(_method, _role), do: {:error, 405, :method_not_allowed}

  defp parse(conn) do
    Plug.Parsers.call(conn, @parsers)
  rescue
    _ in [Plug.Parsers.ParseError, Plug.Parsers.UnsupportedMediaTypeError, Plug.Conn.InvalidQueryError] ->
      reject(conn, 400, :invalid_request)

    _ in Plug.Parsers.RequestTooLargeError ->
      reject(conn, 413, :invalid_request)
  end

  defp reject(conn, status, code) do
    Logger.info("operator_api outcome=rejected code=#{code}")
    conn = if status == 401, do: put_resp_header(conn, "www-authenticate", "Bearer"), else: conn

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: %{code: code}}))
    |> halt()
  end
end
