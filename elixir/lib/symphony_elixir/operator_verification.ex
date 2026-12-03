defmodule SymphonyElixir.OperatorVerification do
  @moduledoc """
  Runs the repository's fixed E2E command from the operator runtime, with revision-bound receipts.
  """

  alias SymphonyElixir.{Config, ManagedProject, OperatorBoard, OperatorScope, OperatorState}
  alias SymphonyElixir.{PathSafety, Project, VerificationCommand, Workflow}

  @legacy_command ["node", "scripts/workspace.mjs", "e2e"]

  @spec available?() :: boolean()
  def available?, do: verification_command() != []

  defp verification_command do
    case Project.current() do
      nil -> @legacy_command
      %{"verification" => [_ | _] = command} -> command
      _ -> []
    end
  end

  @spec run(map() | String.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  def run(issue, opts \\ []) do
    case Project.current() do
      %{"state_root" => _root, "automatic_verification" => %{}} = project ->
        VerificationCommand.with_profile_lock(project, fn -> run_bound(issue, opts) end)

      _project ->
        run_bound(issue, opts)
    end
  end

  defp run_bound(issue, opts) do
    runner = Keyword.get(opts, :runner, &command/3)
    scope = Keyword.get_lazy(opts, :scope, &current_scope/0)

    with :ok <- check_scope(scope),
         [executable | args] = argv <- verification_command(),
         %{"workspace" => workspace} = binding <- OperatorBoard.workspace_binding(issue),
         :ok <- verify_legacy_origin(workspace, binding),
         {:ok, before} <- fingerprint(workspace),
         path = receipt_path(binding, scope),
         identity = receipt_identity(binding, scope),
         evidence = Map.merge(identity, %{"source_sha256" => before, "command" => Enum.join(argv, " "), "argv" => argv}),
         :ok <- check_scope(scope),
         :ok <- save_receipt(path, Map.merge(evidence, %{"status" => "pending", "output" => ""})),
         {output, code} <- runner.(executable, args, cd: workspace),
         :ok <- check_scope(scope),
         ^binding <- OperatorBoard.workspace_binding(issue),
         ^argv <- verification_command(),
         {:ok, after_check} <- fingerprint(workspace) do
      status =
        cond do
          before != after_check -> "stale"
          code == 0 -> "passed"
          true -> "failed"
        end

      result =
        Map.merge(evidence, %{
          "status" => status,
          "exit_code" => code,
          "finished_at" => DateTime.to_iso8601(DateTime.utc_now()),
          "output" => String.slice(output, -16_000, 16_000)
        })

      with :ok <- save_receipt(path, result), do: {:ok, result}
    else
      [] -> {:error, :host_verification_unconfigured}
      {:error, :verification_receipt_write_failed} = error -> error
      {:error, :scope_unavailable} = error -> error
      _ -> {:error, :verification_workspace_or_origin_invalid}
    end
  end

  defp save_receipt(path, result) do
    with true <- is_binary(path),
         {:ok, ^path} <- PathSafety.canonicalize(path),
         :ok <- OperatorState.save(path, result) do
      :ok
    else
      _ -> {:error, :verification_receipt_write_failed}
    end
  end

  defp verify_legacy_origin(_workspace, %{"workflow_id" => _id}), do: :ok

  defp verify_legacy_origin(workspace, _binding) do
    script = Path.join(workspace, "scripts/workspace.mjs")

    with {:ok, origin} <- origin(Path.dirname(Workflow.workflow_file_path())),
         {:ok, ^origin} <- origin(workspace),
         {:ok, ^script} <- PathSafety.canonicalize(script),
         {:ok, %{type: :regular}} <- File.lstat(script) do
      :ok
    else
      _ -> {:error, :invalid_legacy_workspace}
    end
  end

  @spec receipt(map() | String.t()) :: map() | nil
  def receipt(issue) do
    binding = OperatorBoard.workspace_binding(issue)
    receipt_for_binding(binding) || pre_scope_receipt(binding)
  end

  @spec bound_receipt(map() | String.t()) :: map() | nil
  def bound_receipt(issue), do: receipt_for_binding(OperatorBoard.workspace_binding(issue))

  @doc false
  @spec receipt_for_binding(map() | nil) :: map() | nil
  def receipt_for_binding(%{"workspace" => _workspace} = binding) do
    identity = receipt_identity(binding, current_scope())
    read_receipt(binding, fn receipt -> Map.take(receipt, Map.keys(identity)) == identity end, false)
  end

  def receipt_for_binding(_binding), do: nil

  defp pre_scope_receipt(%{"workspace" => _workspace} = binding) when not is_map_key(binding, "workflow_id") do
    case File.lstat(receipt_path(binding) || "") do
      {:ok, _} when is_map_key(binding, "issue_id") -> nil
      _ -> read_receipt(Map.delete(binding, "issue_id"), &pre_scope_identity?/1, true)
    end
  end

  defp pre_scope_receipt(_binding), do: nil

  defp pre_scope_identity?(receipt), do: Map.take(receipt, ["scope", "issue_id", "workflow_id"]) == %{}

  defp read_receipt(binding, matches_identity?, pre_scope?) do
    with path when is_binary(path) <- receipt_path(binding),
         {:ok, ^path} <- PathSafety.canonicalize(path),
         {:ok, %{type: :regular, mode: mode, size: size, links: 1}} when size <= 128_000 <- File.lstat(path),
         0 <- Bitwise.band(mode, 0o077),
         {:ok, content} <- File.read(path),
         {:ok, %{"status" => status, "source_sha256" => source, "output" => output} = result}
         when status in ["pending", "passed", "failed", "stale"] and is_binary(source) and is_binary(output) <-
           Jason.decode(content),
         true <- matches_identity?.(result),
         {:ok, current} <- fingerprint(binding["workspace"]) do
      argv = if pre_scope?, do: Map.get(result, "argv", @legacy_command), else: result["argv"]

      cond do
        status == "pending" -> Map.put(result, "status", "interrupted")
        current != source or argv != verification_command() -> Map.put(result, "status", "stale")
        true -> result
      end
    else
      _ -> nil
    end
  end

  defp current_scope do
    case OperatorScope.current() do
      {:ok, scope} -> scope
      _ -> nil
    end
  end

  defp check_scope(scope) do
    if current_scope() == scope, do: :ok, else: {:error, :scope_unavailable}
  end

  defp receipt_identity(binding, scope) do
    identity = Map.take(binding, ["workflow_id", "issue_id"])
    if scope, do: Map.put(identity, "scope", scope.id), else: identity
  end

  defp receipt_path(binding, scope \\ nil) do
    key = binding["issue_id"] || binding["identifier"]
    workspace_root = if scope, do: scope.root, else: Config.local_workspace_root()

    with true <- OperatorScope.public_id?(key),
         {:ok, root} <- PathSafety.canonicalize(workspace_root) do
      Path.join([root, ".symphony", "verifications", key <> ".json"])
    end
  end

  @spec fingerprint(Path.t()) :: {:ok, String.t()} | {:error, atom()}
  def fingerprint(workspace) do
    with {:ok, workspace} <- PathSafety.canonicalize(workspace),
         {paths, 0} <-
           System.cmd("git", ["-C", workspace, "ls-files", "--cached", "--others", "--exclude-standard", "-z"]),
         {head, 0} <- System.cmd("git", ["-C", workspace, "rev-parse", "HEAD"], stderr_to_stdout: true) do
      digest =
        paths
        |> String.split(<<0>>, trim: true)
        |> Enum.sort()
        |> Enum.reduce(:crypto.hash_init(:sha256) |> :crypto.hash_update(head), fn path, context ->
          full = Path.join(workspace, path)
          directory = Path.dirname(full)
          {:ok, ^directory} = PathSafety.canonicalize(directory)
          content = source_content(full)
          :crypto.hash_update(context, [path, <<0>>, :crypto.hash(:sha256, content)])
        end)
        |> :crypto.hash_final()
        |> Base.encode16(case: :lower)

      {:ok, digest}
    else
      _ -> {:error, :source_fingerprint_unavailable}
    end
  rescue
    _ -> {:error, :source_fingerprint_unavailable}
  end

  defp source_content(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} -> File.read!(path)
      {:ok, %{type: :symlink}} -> File.read_link!(path)
      {:error, :enoent} -> "<deleted>"
    end
  end

  @spec command(String.t(), [String.t()], keyword()) :: {String.t(), integer()}
  def command(executable, args, opts) do
    workdir = Keyword.fetch!(opts, :cd)
    path = if String.contains?(executable, "/"), do: Path.expand(executable, workdir), else: System.find_executable(executable)

    if is_binary(path) and File.regular?(path) do
      execute(path, args, opts)
    else
      {"Host verification executable is unavailable.", 127}
    end
  end

  defp execute(executable, args, opts) do
    tracker_secrets = Config.settings!().tracker.secret_environment_names ++ ManagedProject.environment()

    environment =
      System.get_env()
      |> Enum.filter(fn {name, _} -> name in tracker_secrets or Regex.match?(~r/TOKEN|SECRET|PASSWORD|API_KEY|AUTHORIZATION/i, name) end)
      |> Enum.map(fn {name, _} -> {String.to_charlist(name), false} end)

    port =
      Port.open({:spawn_executable, String.to_charlist(executable)}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        :hide,
        args: Enum.map(args, &String.to_charlist/1),
        cd: String.to_charlist(Keyword.fetch!(opts, :cd)),
        env: environment
      ])

    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 600_000)
    collect(port, deadline, "")
  rescue
    _error in [ArgumentError, ErlangError] -> {"Host verification executable could not start.", 126}
  end

  defp collect(port, deadline, output) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, data}} -> collect(port, deadline, String.slice(output <> data, -64_000, 64_000))
      {^port, {:exit_status, code}} -> {output, code}
    after
      remaining ->
        case Port.info(port, :os_pid) do
          {:os_pid, pid} -> System.cmd("kill", ["-TERM", Integer.to_string(pid)], stderr_to_stdout: true)
          _ -> :ok
        end

        if Port.info(port), do: Port.close(port)
        {output <> "\nHost verification timed out; inspect local services before retrying.", 124}
    end
  end

  defp origin(directory) do
    case System.cmd("git", ["-C", directory, "config", "--get", "remote.origin.url"], stderr_to_stdout: true) do
      {url, 0} when url != "" -> {:ok, String.trim(url)}
      _ -> {:error, :missing_origin}
    end
  end
end
