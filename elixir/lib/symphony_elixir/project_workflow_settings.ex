defmodule SymphonyElixir.ProjectWorkflowSettings do
  @moduledoc """
  Reads the product checkout's workflow settings and saves operator edits through the profile launcher.
  """

  alias SymphonyElixir.PathSafety

  @file_name ".ai/workflow.json"
  @max_bytes 65_536
  @slug ~r/\A[a-z0-9][a-z0-9-]{0,47}\z/
  @uuid ~r/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/
  @missing "Missing required .ai/workflow.json. Set the Linear project and Backlog preference to enable issue pickup."
  @unsafe "Check the path and permissions of .ai/workflow.json. It must be a regular file of at most 64 KiB with one link."
  @invalid "Invalid .ai/workflow.json. Check the repository key, Linear project slug ID and Backlog preference."
  @fields ~w(id repository repository_key origin base_branch guidance state_root linear_project tracker_endpoint)

  @spec status(map() | nil) :: map() | nil
  def status(%{"repository" => repo, "repository_key" => key, "intake_settings" => @file_name} = project) do
    path = Path.join(repo, @file_name)
    pin = project["linear_project"]

    view = %{
      status: :invalid,
      pinned_board: pin,
      board: pin,
      promote_backlog: false,
      revision: "unavailable",
      editable: false,
      message: @unsafe
    }

    with {:ok, ^path} <- PathSafety.canonicalize(path),
         {:ok, %{type: :regular, links: 1, size: size}} when size <= @max_bytes <- File.lstat(path),
         {:ok, bytes} when byte_size(bytes) <= @max_bytes <- File.read(path) do
      revision = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      decode(bytes, key, pin, %{view | revision: revision, editable: true, message: @invalid}, project)
    else
      {:error, :enoent} -> %{view | status: :missing, revision: "missing", editable: true, message: @missing}
      _ -> view
    end
  end

  def status(_), do: nil

  @spec admissible?(map() | nil) :: boolean()
  def admissible?(%{"intake_settings" => _} = project), do: match?(%{status: :ready}, status(project))
  def admissible?(_), do: true

  defp decode(bytes, key, pin, view, project) do
    with {%{"schemaVersion" => 1, "repositoryKey" => ^key, "linear" => %{"projectSlug" => board}, "symphony" => switch}, :ok, ""}
         when is_binary(board) <- JSON.decode(bytes, :ok, object_finish: &unique_fields/2),
         true <- Regex.match?(@slug, board) and not Regex.match?(@uuid, board),
         %{"promoteBacklog" => enabled} when map_size(switch) == 1 and is_boolean(enabled) <- switch do
      if is_nil(pin) or pin == board do
        %{view | status: :ready, board: board, promote_backlog: enabled, message: setup_message(project)}
      else
        %{view | message: ".ai/workflow.json must use the registered Linear project #{pin}."}
      end
    else
      _ -> view
    end
  catch
    :duplicate_field -> view
  end

  defp unique_fields(fields, parent) do
    object = Map.new(fields)
    if map_size(object) != length(fields), do: throw(:duplicate_field)
    {object, parent}
  end

  defp setup_message(%{"setup_required" => true} = project) do
    with path when is_binary(path) <- project["setup_status_file"],
         true <- Path.dirname(path) == project["state_root"] and String.starts_with?(Path.basename(path), "setup-"),
         {:ok, %{type: :regular, size: size}} when size in 1..2048 <- File.lstat(path),
         {:ok, message} <- File.read(path) do
      String.trim(message)
    else
      _ -> "Starting the configured dashboard…"
    end
  end

  defp setup_message(_), do: nil

  @spec save(map() | nil, String.t(), String.t(), boolean()) :: {:ok, map()} | {:error, String.t()}
  def save(%{"intake_settings" => @file_name, "helper" => helper} = project, revision, board, enabled)
      when is_binary(revision) and is_binary(board) and byte_size(board) <= 128 and is_boolean(enabled) and
             is_binary(helper) do
    payload = %{project: Map.take(project, @fields), revision: revision, board: board, enabled: enabled}
    launcher = Path.join(Path.dirname(helper), "symphony_project.py")

    case System.cmd("python3", ["-I", "-B", launcher, "--save-workflow-settings", Jason.encode!(payload)], stderr_to_stdout: true) do
      {_output, 0} -> {:ok, status(project)}
      {output, _code} -> {:error, output |> String.trim() |> String.slice(0, 512)}
    end
  rescue
    ErlangError -> {:error, "The Symphony host could not start its settings writer."}
  end

  def save(_, _, _, _), do: {:error, "Enter a Linear project slug ID and choose the Backlog preference."}
end
