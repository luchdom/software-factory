# Modified for Software Factory.

defmodule SymphonyElixir.HttpServer do
  @moduledoc """
  Compatibility facade that starts the Phoenix observability endpoint when enabled.
  """

  alias SymphonyElixir.{Config, Orchestrator}
  alias SymphonyElixirWeb.Endpoint

  @secret_key_bytes 48
  @operator_credentials_key {__MODULE__, :operator_credentials}
  @operator_scope_key {__MODULE__, :operator_scope}
  @read_token "SYMPHONY_OPERATOR_READ_TOKEN"
  @write_token "SYMPHONY_OPERATOR_WRITE_TOKEN"

  @spec consume_operator_credentials() :: :ok
  def consume_operator_credentials do
    read = token_digest(System.get_env(@read_token))
    write = token_digest(System.get_env(@write_token))

    System.delete_env(@read_token)
    System.delete_env(@write_token)
    :persistent_term.erase(@operator_scope_key)

    if is_binary(read) and is_binary(write) and not Plug.Crypto.secure_compare(read, write) do
      :persistent_term.put(@operator_credentials_key, {read, write})
    else
      :persistent_term.erase(@operator_credentials_key)
    end

    :ok
  end

  @doc false
  @spec pin_operator_scope(String.t() | :unavailable) :: :ok | {:error, :scope_unavailable}
  def pin_operator_scope(scope) do
    case :persistent_term.get(@operator_scope_key, nil) do
      nil ->
        :persistent_term.put(@operator_scope_key, scope)
        :ok

      ^scope ->
        :ok

      _ ->
        {:error, :scope_unavailable}
    end
  end

  @spec operator_api_enabled?() :: boolean()
  def operator_api_enabled?, do: :persistent_term.get(@operator_credentials_key, nil) != nil

  @spec operator_api_role(term()) :: :read | :write | nil
  def operator_api_role(token) do
    with {read, write} <- :persistent_term.get(@operator_credentials_key, nil),
         digest when is_binary(digest) <- token_digest(token) do
      cond do
        Plug.Crypto.secure_compare(digest, read) -> :read
        Plug.Crypto.secure_compare(digest, write) -> :write
        true -> nil
      end
    else
      _ -> nil
    end
  end

  defp token_digest(token) when is_binary(token) and byte_size(token) in 1..512 do
    if Regex.match?(~r/\A[A-Za-z0-9._~+\/=-]+\z/, token), do: :crypto.hash(:sha256, token)
  end

  defp token_digest(_token), do: nil

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  @spec start_link(keyword()) :: GenServer.on_start() | :ignore
  def start_link(opts \\ []) do
    case Keyword.get(opts, :port, Config.server_port()) do
      port when is_integer(port) and port >= 0 ->
        host = Keyword.get(opts, :host, Config.settings!().server.host)
        orchestrator = Keyword.get(opts, :orchestrator, Orchestrator)
        snapshot_timeout_ms = Keyword.get(opts, :snapshot_timeout_ms, 15_000)

        with {:ok, ip} <- parse_host(host) do
          endpoint_opts = [
            server: true,
            http: [ip: ip, port: port],
            url: [host: normalize_host(host)],
            orchestrator: orchestrator,
            snapshot_timeout_ms: snapshot_timeout_ms,
            operator_controls_enabled: loopback?(ip),
            secret_key_base: secret_key_base()
          ]

          endpoint_config =
            :symphony_elixir
            |> Application.get_env(Endpoint, [])
            |> Keyword.merge(endpoint_opts)
            |> configure_origin(ip)

          Application.put_env(:symphony_elixir, Endpoint, endpoint_config)
          Endpoint.start_link()
        end

      _ ->
        :ignore
    end
  end

  @spec operator_enabled?() :: boolean()
  def operator_enabled? do
    with port when is_integer(port) <- Config.server_port(),
         {:ok, ip} <- parse_host(Config.settings!().server.host) do
      loopback?(ip)
    else
      _ -> false
    end
  end

  defp loopback?(ip), do: ip in [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]

  defp configure_origin(config, ip) do
    if loopback?(ip), do: Keyword.put(config, :check_origin, ["//localhost", "//127.0.0.1", "//[::1]"]), else: config
  end

  @spec bound_port(term()) :: non_neg_integer() | nil
  def bound_port(_server \\ __MODULE__) do
    case Bandit.PhoenixAdapter.server_info(Endpoint, :http) do
      {:ok, {_ip, port}} when is_integer(port) -> port
      _ -> nil
    end
  rescue
    _error -> nil
  catch
    :exit, _reason -> nil
  end

  defp parse_host({_, _, _, _} = ip), do: {:ok, ip}
  defp parse_host({_, _, _, _, _, _, _, _} = ip), do: {:ok, ip}

  defp parse_host(host) when is_binary(host) do
    charhost = String.to_charlist(host)

    case :inet.parse_address(charhost) do
      {:ok, ip} ->
        {:ok, ip}

      {:error, _reason} ->
        case :inet.getaddr(charhost, :inet) do
          {:ok, ip} -> {:ok, ip}
          {:error, _reason} -> :inet.getaddr(charhost, :inet6)
        end
    end
  end

  defp normalize_host(host) when host in ["", nil], do: "127.0.0.1"
  defp normalize_host(host) when is_binary(host), do: host
  defp normalize_host(host), do: to_string(host)

  defp secret_key_base do
    Base.encode64(:crypto.strong_rand_bytes(@secret_key_bytes), padding: false)
  end
end
