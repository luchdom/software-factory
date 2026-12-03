# Modified for Software Factory.

defmodule SymphonyElixir.Workspace do
  @moduledoc """
  Creates isolated per-issue workspaces for parallel Codex agents.
  """

  require Logger
  alias SymphonyElixir.{PathSafety, Project, SSH, WorkflowStore}

  @remote_workspace_marker "__SYMPHONY_WORKSPACE__"

  @type worker_host :: String.t() | nil

  @spec create_for_issue(map() | String.t() | nil, worker_host(), keyword()) ::
          {:ok, Path.t()} | {:error, term()}
  def create_for_issue(issue_or_identifier, worker_host \\ nil, opts \\ []) do
    context = lifecycle(opts)

    case {context.settings.project, worker_host} do
      {nil, _host} ->
        create_legacy_workspace(issue_or_identifier, worker_host, context)

      {%{} = project, nil} ->
        with {:ok, binding} <- Project.prepare(issue_or_identifier, project), do: {:ok, binding["workspace"]}

      {%{}, _host} ->
        {:error, :remote_project_workspaces_unsupported}
    end
  end

  defp lifecycle([]) do
    case WorkflowStore.workspace_settings() do
      {:ok, context} -> Map.put(context, :admitted?, false)
      {:error, reason} -> raise ArgumentError, "Invalid WORKFLOW.md config: #{inspect(reason)}"
    end
  end

  defp lifecycle(opts) do
    %{settings: Keyword.fetch!(opts, :settings), workspace_root: Keyword.fetch!(opts, :workspace_root), admitted?: true}
  end

  defp create_legacy_workspace(issue_or_identifier, worker_host, context) do
    issue_context = issue_context(issue_or_identifier)

    try do
      safe_id = workspace_key(issue_or_identifier)

      with {:ok, workspace} <- workspace_path_for_issue(safe_id, worker_host, context),
           :ok <- validate_workspace_path(workspace, worker_host, context),
           {:ok, workspace, created?} <- ensure_workspace(workspace, worker_host, context) do
        case maybe_run_after_create_hook(workspace, issue_context, created?, worker_host, context) do
          :ok ->
            {:ok, workspace}

          {:error, _reason} = error ->
            cleanup_failed_new_workspace(workspace, worker_host, context)
            error
        end
      end
    rescue
      error in [ArgumentError, ErlangError, File.Error] ->
        Logger.error("Workspace creation failed #{issue_log_context(issue_context)} worker_host=#{worker_host_for_log(worker_host)} error=#{Exception.message(error)}")
        {:error, error}
    end
  end

  defp ensure_workspace(workspace, nil, _context) do
    cond do
      File.dir?(workspace) ->
        {:ok, workspace, false}

      File.exists?(workspace) ->
        File.rm_rf!(workspace)
        create_workspace(workspace)

      true ->
        create_workspace(workspace)
    end
  end

  defp ensure_workspace(workspace, worker_host, context) when is_binary(worker_host) do
    script =
      [
        "set -eu",
        remote_workspace_assignment(workspace, context, true),
        "if [ -d \"$workspace\" ]; then",
        "  created=0",
        "elif [ -e \"$workspace\" ]; then",
        "  rm -rf \"$workspace\"",
        "  mkdir -p \"$workspace\"",
        "  created=1",
        "else",
        "  mkdir -p \"$workspace\"",
        "  created=1",
        "fi",
        "cd -- \"$workspace\"",
        "printf '%s\\t%s\\t%s\\n' '#{@remote_workspace_marker}' \"$created\" \"$(pwd -P)\""
      ]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    case run_remote_command(worker_host, script, context.settings.hooks.timeout_ms) do
      {:ok, {output, 0}} ->
        parse_remote_workspace_output(output)

      {:ok, {output, status}} ->
        {:error, {:workspace_prepare_failed, worker_host, status, output}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_workspace(workspace) do
    File.rm_rf!(workspace)
    File.mkdir_p!(workspace)
    {:ok, workspace, true}
  end

  @spec remove(Path.t(), worker_host(), keyword()) :: {:ok, [String.t()]} | {:error, term(), String.t()}
  def remove(workspace, worker_host \\ nil, opts \\ []) do
    context = lifecycle(opts)
    if context.settings.project, do: {:ok, []}, else: remove_legacy(workspace, worker_host, context)
  end

  defp remove_legacy(workspace, nil, context) do
    case context.admitted? or File.exists?(workspace) do
      true ->
        case validate_workspace_path(workspace, nil, context) do
          :ok ->
            remove_local_workspace(workspace, context)

          {:error, reason} ->
            {:error, reason, ""}
        end

      false ->
        File.rm_rf(workspace)
    end
  end

  defp remove_legacy(workspace, worker_host, context) when is_binary(worker_host) do
    maybe_run_before_remove_hook(workspace, worker_host, context)

    script =
      [
        remote_workspace_assignment(workspace, context, false),
        "rm -rf \"$workspace\""
      ]
      |> Enum.join("\n")

    case run_remote_command(worker_host, script, context.settings.hooks.timeout_ms) do
      {:ok, {_output, 0}} ->
        {:ok, []}

      {:ok, {output, status}} ->
        {:error, {:workspace_remove_failed, worker_host, status, output}, ""}

      {:error, reason} ->
        {:error, reason, ""}
    end
  end

  @doc false
  @spec remove_recorded(Path.t(), worker_host(), keyword()) :: {:ok, [String.t()]} | {:error, term(), String.t()}
  def remove_recorded(workspace, worker_host, opts \\ []) do
    context = lifecycle(opts)
    if context.settings.project, do: {:ok, []}, else: remove_recorded_legacy(workspace, worker_host, context)
  end

  defp remove_recorded_legacy(workspace, nil, context) when is_binary(workspace) do
    if Path.type(workspace) == :absolute do
      root = if context.admitted?, do: context.workspace_root, else: Path.dirname(workspace)

      case validate_local_workspace_path(workspace, root, context.admitted?) do
        :ok ->
          remove_local_workspace(workspace, context)

        {:error, reason} ->
          {:error, reason, ""}
      end
    else
      {:error, {:workspace_path_unreadable, workspace, :not_absolute}, ""}
    end
  end

  defp remove_recorded_legacy(workspace, worker_host, context) when is_binary(workspace) and is_binary(worker_host) do
    remove_legacy(workspace, worker_host, context)
  end

  defp remove_recorded_legacy(workspace, _worker_host, _context) do
    {:error, {:workspace_path_unreadable, workspace, :invalid}, ""}
  end

  defp remove_local_workspace(workspace, context) do
    maybe_run_before_remove_hook(workspace, nil, context)
    remove_local_files(workspace, context)
  end

  defp remove_local_files(workspace, context) do
    case validate_admitted_path(workspace, nil, context) do
      :ok -> File.rm_rf(workspace)
      {:error, reason} -> {:error, reason, workspace}
    end
  end

  @spec remove_issue_workspaces(term(), worker_host(), keyword()) :: :ok
  def remove_issue_workspaces(issue, worker_host \\ nil, opts \\ []) do
    context = lifecycle(opts)
    if context.settings.project, do: :ok, else: remove_issue_workspaces_legacy(issue, worker_host, context)
  end

  defp remove_issue_workspaces_legacy(%{id: _issue_id, identifier: identifier}, worker_host, context)
       when is_nil(worker_host) or is_binary(worker_host),
       do: remove_workspaces(workspace_key(identifier), worker_host, context)

  defp remove_issue_workspaces_legacy(identifier, worker_host, context)
       when is_binary(identifier) and (is_nil(worker_host) or is_binary(worker_host)),
       do: remove_workspaces(workspace_key(identifier), worker_host, context)

  defp remove_issue_workspaces_legacy(_identifier, _worker_host, _context), do: :ok

  defp remove_workspaces(key, worker_host, context) do
    Enum.each(workspace_hosts(worker_host, context.settings.worker.ssh_hosts), fn host ->
      with {:ok, workspace} <- workspace_path_for_issue(key, host, context), do: remove_legacy(workspace, host, context)
    end)
  end

  defp workspace_hosts(nil, []), do: [nil]
  defp workspace_hosts(nil, hosts), do: hosts
  defp workspace_hosts(host, _hosts), do: [host]

  @spec run_before_run_hook(Path.t(), map() | String.t() | nil, worker_host(), keyword()) ::
          :ok | {:error, term()}
  def run_before_run_hook(workspace, issue_or_identifier, worker_host \\ nil, opts \\ []) when is_binary(workspace) do
    context = lifecycle(opts)
    run_configured_hook(context.settings.hooks.before_run, workspace, issue_context(issue_or_identifier), "before_run", worker_host, context)
  end

  @spec run_after_run_hook(Path.t(), map() | String.t() | nil, worker_host(), keyword()) :: :ok
  def run_after_run_hook(workspace, issue_or_identifier, worker_host \\ nil, opts \\ []) when is_binary(workspace) do
    context = lifecycle(opts)

    context.settings.hooks.after_run
    |> run_configured_hook(workspace, issue_context(issue_or_identifier), "after_run", worker_host, context)
    |> ignore_hook_failure()
  end

  defp workspace_path_for_issue(safe_id, nil, context) when is_binary(safe_id) do
    context.workspace_root
    |> Path.join(safe_id)
    |> PathSafety.canonicalize()
  end

  defp workspace_path_for_issue(safe_id, worker_host, context) when is_binary(safe_id) and is_binary(worker_host) do
    {:ok, Path.join(context.settings.workspace.root, safe_id)}
  end

  @doc """
  Returns the collision-safe directory name for an issue identifier.

  The hash is derived from the original identifier so callers that only know the identifier can
  derive the same key as callers holding a full tracker issue.
  """
  @spec workspace_key(map() | String.t() | nil) :: String.t()
  def workspace_key(%{identifier: identifier}), do: workspace_key(identifier)

  def workspace_key(identifier) when is_binary(identifier) do
    safe_identifier = safe_identifier(identifier)

    if safe_identifier == identifier do
      safe_identifier
    else
      "#{safe_identifier}--#{short_identifier_hash(identifier)}"
    end
  end

  def workspace_key(_identifier), do: "issue"

  defp safe_identifier(identifier) when is_binary(identifier),
    do: String.replace(identifier, ~r/[^a-zA-Z0-9._-]/, "_")

  defp short_identifier_hash(identifier) do
    :crypto.hash(:sha256, identifier)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  defp maybe_run_after_create_hook(workspace, issue_context, true, worker_host, context) do
    run_configured_hook(context.settings.hooks.after_create, workspace, issue_context, "after_create", worker_host, context)
  end

  defp maybe_run_after_create_hook(_workspace, _issue, false, _worker_host, _context), do: :ok

  defp cleanup_failed_new_workspace(workspace, nil, context) do
    case remove_local_files(workspace, context) do
      {:ok, _removed} ->
        :ok

      {:error, reason, path} ->
        Logger.warning("Failed to remove partial workspace path=#{path} reason=#{inspect(reason)}")
    end
  end

  defp cleanup_failed_new_workspace(workspace, worker_host, context) when is_binary(worker_host) do
    script = [remote_workspace_assignment(workspace, context, false), "rm -rf \"$workspace\""] |> Enum.join("\n")

    case run_remote_command(worker_host, script, context.settings.hooks.timeout_ms) do
      {:ok, {_output, 0}} ->
        :ok

      result ->
        Logger.warning("Failed to remove partial workspace worker_host=#{worker_host_for_log(worker_host)} result=#{inspect(result)}")
    end
  end

  defp maybe_run_before_remove_hook(workspace, nil, context) do
    if File.dir?(workspace) do
      context.settings.hooks.before_remove
      |> run_configured_hook(workspace, issue_context(Path.basename(workspace)), "before_remove", nil, context)
      |> ignore_hook_failure()
    end
  end

  defp maybe_run_before_remove_hook(workspace, worker_host, context) when is_binary(worker_host) do
    case context.settings.hooks.before_remove do
      nil ->
        :ok

      command ->
        script =
          [
            remote_workspace_assignment(workspace, context, false),
            "if [ -d \"$workspace\" ]; then",
            "  cd -- \"$workspace\" || exit 1",
            "  #{command}",
            "fi"
          ]
          |> Enum.join("\n")

        run_remote_command(worker_host, script, context.settings.hooks.timeout_ms)
        |> case do
          {:ok, {output, status}} ->
            handle_hook_command_result(
              {output, status},
              workspace,
              %{issue_id: nil, issue_identifier: Path.basename(workspace)},
              "before_remove"
            )

          {:error, _reason} = error ->
            error
        end
        |> ignore_hook_failure()
    end
  end

  defp ignore_hook_failure(:ok), do: :ok
  defp ignore_hook_failure({:error, _reason}), do: :ok

  defp run_configured_hook(nil, _workspace, _issue, _hook_name, _host, _context), do: :ok

  defp run_configured_hook(command, workspace, issue, hook_name, worker_host, context) do
    with :ok <- validate_admitted_path(workspace, worker_host, context) do
      run_hook(command, workspace, issue, hook_name, worker_host, context)
    end
  end

  defp run_hook(command, workspace, issue_context, hook_name, nil, context) do
    timeout_ms = context.settings.hooks.timeout_ms

    Logger.info("Running workspace hook hook=#{hook_name} #{issue_log_context(issue_context)} workspace=#{workspace} worker_host=local")

    task =
      Task.async(fn ->
        System.cmd("sh", ["-lc", command], cd: workspace, stderr_to_stdout: true)
      end)

    case Task.yield(task, timeout_ms) do
      {:ok, cmd_result} ->
        handle_hook_command_result(cmd_result, workspace, issue_context, hook_name)

      nil ->
        Task.shutdown(task, :brutal_kill)

        Logger.warning("Workspace hook timed out hook=#{hook_name} #{issue_log_context(issue_context)} workspace=#{workspace} worker_host=local timeout_ms=#{timeout_ms}")

        {:error, {:workspace_hook_timeout, hook_name, timeout_ms}}
    end
  end

  defp run_hook(command, workspace, issue_context, hook_name, worker_host, context) when is_binary(worker_host) do
    Logger.info("Running workspace hook hook=#{hook_name} #{issue_log_context(issue_context)} workspace=#{workspace} worker_host=#{worker_host}")

    script = remote_workspace_assignment(workspace, context, false) <> "\ncd -- \"$workspace\" || exit 1\n" <> command

    case run_remote_command(worker_host, script, context.settings.hooks.timeout_ms) do
      {:ok, cmd_result} -> handle_hook_command_result(cmd_result, workspace, issue_context, hook_name)
      {:error, _reason} = error -> error
    end
  end

  defp handle_hook_command_result({_output, 0}, _workspace, _issue_id, _hook_name) do
    :ok
  end

  defp handle_hook_command_result({output, status}, workspace, issue_context, hook_name) do
    sanitized_output = sanitize_hook_output_for_log(output)

    Logger.warning("Workspace hook failed hook=#{hook_name} #{issue_log_context(issue_context)} workspace=#{workspace} status=#{status} output=#{inspect(sanitized_output)}")

    {:error, {:workspace_hook_failed, hook_name, status, output}}
  end

  defp sanitize_hook_output_for_log(output, max_bytes \\ 2_048) do
    binary_output = IO.iodata_to_binary(output)

    case byte_size(binary_output) <= max_bytes do
      true ->
        binary_output

      false ->
        binary_part(binary_output, 0, max_bytes) <> "... (truncated)"
    end
  end

  defp validate_admitted_path(workspace, worker_host, %{admitted?: true} = context), do: validate_workspace_path(workspace, worker_host, context)
  defp validate_admitted_path(_workspace, _host, _context), do: :ok

  defp validate_workspace_path(workspace, nil, context) when is_binary(workspace) do
    validate_local_workspace_path(workspace, context.workspace_root, context.admitted?)
  end

  defp validate_workspace_path(workspace, worker_host, _context)
       when is_binary(workspace) and is_binary(worker_host) do
    cond do
      String.trim(workspace) == "" ->
        {:error, {:workspace_path_unreadable, workspace, :empty}}

      String.contains?(workspace, ["\n", "\r", <<0>>]) ->
        {:error, {:workspace_path_unreadable, workspace, :invalid_characters}}

      true ->
        :ok
    end
  end

  defp validate_local_workspace_path(workspace, workspace_root, admitted?)
       when is_binary(workspace) and is_binary(workspace_root) do
    expanded_workspace = Path.expand(workspace)
    expanded_root = Path.expand(workspace_root)
    expanded_root_prefix = expanded_root <> "/"

    with {:ok, canonical_workspace} <- PathSafety.canonicalize(expanded_workspace),
         {:ok, canonical_root} <- PathSafety.canonicalize(expanded_root) do
      canonical_root_prefix = canonical_root <> "/"

      cond do
        admitted? and canonical_root != workspace_root ->
          {:error, {:workspace_path_unreadable, workspace_root, :root_changed}}

        canonical_workspace == canonical_root ->
          {:error, {:workspace_equals_root, canonical_workspace, canonical_root}}

        String.starts_with?(canonical_workspace <> "/", canonical_root_prefix) ->
          :ok

        String.starts_with?(expanded_workspace <> "/", expanded_root_prefix) ->
          {:error, {:workspace_symlink_escape, expanded_workspace, canonical_root}}

        true ->
          {:error, {:workspace_outside_root, canonical_workspace, canonical_root}}
      end
    else
      {:error, {:path_canonicalize_failed, path, reason}} ->
        {:error, {:workspace_path_unreadable, path, reason}}
    end
  end

  defp remote_workspace_assignment(workspace, %{admitted?: false}, _prepare?), do: remote_shell_assign("workspace", workspace)

  defp remote_workspace_assignment(workspace, %{settings: %{workspace: %{root: root}}}, prepare?) do
    [
      remote_shell_assign("workspace", workspace),
      remote_shell_assign("workspace_root", root),
      if(prepare?, do: "mkdir -p -- \"$workspace_root\" || exit 1", else: ""),
      ~S"""
      workspace_root=$(cd -- "$workspace_root" && pwd -P) || exit 1
      workspace_parent=$(cd -- "$(dirname -- "$workspace")" && pwd -P) || exit 1
      workspace_name=$(basename -- "$workspace") || exit 1
      case "$workspace_name" in "" | "." | "..") exit 1 ;; esac
      workspace="${workspace_parent%/}/$workspace_name"
      case "$workspace" in "${workspace_root%/}"/*) ;; *) exit 1 ;; esac
      [ ! -L "$workspace" ] || exit 1
      """
    ]
    |> Enum.join("\n")
  end

  defp remote_shell_assign(variable_name, raw_path)
       when is_binary(variable_name) and is_binary(raw_path) do
    [
      "#{variable_name}=#{shell_escape(raw_path)}",
      "case \"$#{variable_name}\" in",
      "  '~') #{variable_name}=\"$HOME\" ;;",
      "  '~/'*) " <> variable_name <> "=\"$HOME/${" <> variable_name <> "#\\~/}\" ;;",
      "esac"
    ]
    |> Enum.join("\n")
  end

  defp parse_remote_workspace_output(output) do
    lines = String.split(IO.iodata_to_binary(output), "\n", trim: true)

    payload =
      Enum.find_value(lines, fn line ->
        case String.split(line, "\t", parts: 3) do
          [@remote_workspace_marker, created, path] when created in ["0", "1"] and path != "" ->
            {created == "1", path}

          _ ->
            nil
        end
      end)

    case payload do
      {created?, workspace} when is_boolean(created?) and is_binary(workspace) ->
        {:ok, workspace, created?}

      _ ->
        {:error, {:workspace_prepare_failed, :invalid_output, output}}
    end
  end

  defp run_remote_command(worker_host, script, timeout_ms)
       when is_binary(worker_host) and is_binary(script) and is_integer(timeout_ms) and timeout_ms > 0 do
    task =
      Task.async(fn ->
        SSH.run(worker_host, script, stderr_to_stdout: true)
      end)

    case Task.yield(task, timeout_ms) do
      {:ok, result} ->
        result

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, {:workspace_hook_timeout, "remote_command", timeout_ms}}
    end
  end

  defp shell_escape(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end

  defp worker_host_for_log(nil), do: "local"
  defp worker_host_for_log(worker_host), do: worker_host

  defp issue_context(%{id: issue_id, identifier: identifier}) do
    %{
      issue_id: issue_id,
      issue_identifier: identifier || "issue"
    }
  end

  defp issue_context(identifier) when is_binary(identifier) do
    %{
      issue_id: nil,
      issue_identifier: identifier
    }
  end

  defp issue_context(_identifier) do
    %{
      issue_id: nil,
      issue_identifier: "issue"
    }
  end

  defp issue_log_context(%{issue_id: issue_id, issue_identifier: issue_identifier}) do
    "issue_id=#{issue_id || "n/a"} issue_identifier=#{issue_identifier || "issue"}"
  end
end
