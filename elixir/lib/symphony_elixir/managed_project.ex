defmodule SymphonyElixir.ManagedProject do
  @moduledoc """
  Checks the loopback manager's private, per-activation authority.
  """

  alias SymphonyElixir.Config

  @authority "SYMPHONY_MANAGER_AUTHORITY"
  @lease "SYMPHONY_MANAGER_LEASE"
  @url "SYMPHONY_MANAGER_URL"
  @telegram "SYMPHONY_MANAGER_TELEGRAM_FILE"

  @spec environment() :: [String.t()]
  def environment, do: [@authority, @lease, @url, @telegram]

  @spec managed?() :: boolean()
  def managed?, do: is_binary(System.get_env(@authority))

  @spec admitted?() :: boolean()
  def admitted?, do: activation_phase() in [:standalone, "active"]

  @spec retry_authority() :: :normal | :draining | :unavailable
  def retry_authority do
    case activation_phase() do
      phase when phase in [:standalone, "active"] -> :normal
      "switching" -> :draining
      _ -> :unavailable
    end
  end

  @spec authorize() :: :ok | {:error, :managed_project_inactive}
  def authorize, do: if(admitted?(), do: :ok, else: {:error, :managed_project_inactive})

  defp activation_phase do
    case System.get_env(@authority) do
      nil -> :standalone
      path -> grant_phase(path, Config.launched_project_id(), System.get_env(@lease), owner())
    end
  end

  defp owner, do: if(Config.external_observer?(), do: "external", else: "symphony")

  defp grant_phase(path, project, lease, owner) when is_binary(project) and is_binary(lease) and lease != "" do
    with :absolute <- Path.type(path),
         {:ok, %{type: :regular, mode: mode, size: size}} when size <= 8_192 <- File.lstat(path),
         0 <- Bitwise.band(mode, 0o077),
         {:ok, body} <- File.read(path),
         {:ok, %{"phase" => phase, "project" => ^project, "lease" => ^lease, "owner" => ^owner}} <- Jason.decode(body) do
      if phase == "active" or (phase == "switching" and owner == "symphony"), do: phase
    else
      _ -> nil
    end
  end

  defp grant_phase(_path, _project, _lease, _owner), do: nil

  @spec settings_origin() :: String.t() | nil
  def settings_origin do
    with true <- managed?(),
         url when is_binary(url) <- System.get_env(@url),
         %URI{scheme: "http", host: "127.0.0.1", port: port, userinfo: nil, path: nil, query: nil, fragment: nil}
         when port in 1..65_535 <- URI.parse(url) do
      url
    else
      _ -> nil
    end
  end

  @spec telegram_file() :: String.t() | nil
  def telegram_file, do: System.get_env(@telegram)
end
