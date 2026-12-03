defmodule SymphonyElixir.OperatorScope do
  @moduledoc false

  alias SymphonyElixir.{PathSafety, WorkflowStore}

  @type t :: %{
          id: String.t(),
          kind: :profile | :raw,
          profile_id: String.t() | nil,
          tracker_project: String.t(),
          root: Path.t()
        }

  @profile_keys ~w(id linear_project repository repository_key origin)

  @spec current() :: {:ok, t()} | {:error, :scope_unavailable}
  def current do
    with {:ok, scope, _tracker} <- capture(), do: {:ok, scope}
  end

  @spec observation_id() :: String.t() | :memory | nil
  def observation_id do
    case WorkflowStore.snapshot() do
      {:ok, snapshot} -> observation_id(snapshot)
      {:error, _reason} -> nil
    end
  end

  @doc false
  @spec observation_id(WorkflowStore.snapshot()) :: String.t() | :memory | nil
  def observation_id(%{settings: %{tracker: %{kind: "memory"}}}), do: :memory

  def observation_id(snapshot) do
    case identify(snapshot) do
      {:ok, scope} -> scope.id
      {:error, :scope_unavailable} -> nil
    end
  end

  @doc false
  @spec capture() :: {:ok, t(), map()} | {:error, :scope_unavailable}
  def capture do
    with {:ok, %{settings: %{tracker: tracker}} = snapshot} <- WorkflowStore.snapshot(),
         {:ok, scope} <- identify(snapshot) do
      {:ok, scope, tracker}
    else
      _ -> {:error, :scope_unavailable}
    end
  end

  defp identify(%{
         path: path,
         workspace_root: root,
         settings: %{project: project, tracker: %{kind: "linear", project_slug: slug, endpoint: endpoint}}
       })
       when is_binary(root) do
    workflow = Path.expand(path)

    with true <- public_id?(slug),
         {:ok, service} <- tracker_service(endpoint),
         {:ok, %{type: :directory}} <- File.lstat(root),
         {:ok, kind, profile_id, owner} <- owner(project, slug, root, endpoint, workflow) do
      id = digest({kind, owner, service, slug, root})
      {:ok, %{id: id, kind: kind, profile_id: profile_id, tracker_project: slug, root: root}}
    else
      _ -> {:error, :scope_unavailable}
    end
  end

  defp identify(_snapshot), do: {:error, :scope_unavailable}

  defp owner(nil, _slug, _root, _endpoint, workflow) do
    with {:ok, workflow} <- PathSafety.canonicalize(workflow),
         {:ok, %{type: :regular}} <- File.lstat(workflow) do
      {:ok, :raw, nil, workflow}
    end
  end

  defp owner(%{"id" => id, "linear_project" => slug, "state_root" => root} = project, slug, root, endpoint, _workflow) do
    path = Path.join(root, "identity.json")
    expected = project |> Map.take(@profile_keys) |> Map.put("tracker_endpoint", endpoint)

    with true <- public_id?(id),
         {:ok, %{type: :regular, mode: mode, links: 1, size: size}} when size <= 16_384 <- File.lstat(path),
         0 <- Bitwise.band(mode, 0o077),
         {:ok, content} <- File.read(path),
         {:ok, identity} when is_map(identity) <- Jason.decode(content),
         true <- Map.take(identity, Map.keys(expected)) == expected do
      {:ok, :profile, id, id}
    end
  end

  defp owner(_project, _slug, _root, _endpoint, _workflow), do: {:error, :scope_unavailable}

  defp tracker_service(endpoint) when is_binary(endpoint) do
    case URI.new(endpoint) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil, query: nil, port: port, path: path}}
      when scheme in ["https", "http"] and is_binary(host) and byte_size(host) > 0 ->
        {:ok, {scheme, String.downcase(host), port, path || "/"}}

      _ ->
        {:error, :scope_unavailable}
    end
  end

  defp tracker_service(_endpoint), do: {:error, :scope_unavailable}

  @spec public_id?(term()) :: boolean()
  def public_id?(id) when is_binary(id) and byte_size(id) <= 128,
    do: Regex.match?(~r/\A[A-Za-z0-9_-][A-Za-z0-9_.:-]*\z/, id)

  def public_id?(_id), do: false

  @spec digest(term()) :: String.t()
  def digest(term) do
    :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
    |> Base.encode16(case: :lower)
  end
end
