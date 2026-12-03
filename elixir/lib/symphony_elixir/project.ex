defmodule SymphonyElixir.Project do
  @moduledoc """
  Resolves issue registrations in the target repository through the trusted host helper.
  """

  alias SymphonyElixir.{Config, PathSafety}

  @required ~w(id name repository_key repository origin base_branch linear_project state_root helper)

  @spec current() :: map() | nil
  def current, do: Config.settings!().project

  @doc false
  @spec validate_settings(map()) :: :ok | {:error, term()}
  def validate_settings(%{project: nil}), do: :ok

  def validate_settings(%{project: project} = settings) do
    valid? =
      valid_project_fields?(project) and
        valid_tracker?(project, settings) and
        settings.workspace.root == project["state_root"] and settings.worker.ssh_hosts == [] and
        !settings.codex.allow_workspace_git_write and
        Enum.all?([:after_create, :before_run, :after_run, :before_remove], &is_nil(Map.fetch!(settings.hooks, &1)))

    if valid?, do: :ok, else: {:error, {:invalid_workflow_config, "Project settings do not match the local repository, tracker, or workspace policy"}}
  end

  defp valid_tracker?(%{"setup_required" => true} = project, settings) do
    project["intake_settings"] == ".ai/workflow.json" and settings.tracker.kind == "memory" and
      settings.server.host == "127.0.0.1" and settings.server.port == project["port"]
  end

  defp valid_tracker?(project, settings), do: settings.tracker.kind == "linear" and settings.tracker.project_slug == project["linear_project"]

  defp valid_project_fields?(project) do
    fields = if project["setup_required"] == true, do: @required -- ["linear_project"], else: @required

    Enum.all?(fields, &(is_binary(project[&1]) and String.trim(project[&1]) != "")) and
      Enum.all?(~w(repository state_root helper), &(Path.type(project[&1]) == :absolute))
  end

  @spec setup?() :: boolean()
  def setup?, do: match?({:ok, %{config: %{"project" => %{"setup_required" => true}}}}, SymphonyElixir.Workflow.current())

  @spec prepare(map(), map() | nil) :: {:ok, map()} | {:error, term()}
  def prepare(issue, project \\ current()), do: invoke("prepare", issue, project)

  @spec inspect_issue(map() | String.t(), map() | nil) :: {:ok, map()} | {:error, term()}
  def inspect_issue(issue, project \\ current()), do: invoke("inspect", issue, project)

  @spec unprepared_for_recovery?(map()) :: boolean()
  def unprepared_for_recovery?(issue), do: invoke("inspect-recovery", issue, current()) == {:error, :project_workspace_unprepared}

  defp invoke(action, issue, project) do
    with %{} <- project,
         %{"identifier" => identifier} = observation when is_binary(identifier) <- observation(issue),
         {:ok, binding} <- run_helper(project, action, observation),
         true <- valid_binding?(project, observation, binding) do
      {:ok, binding}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_project_issue_registration}
    end
  end

  defp observation(identifier) when is_binary(identifier), do: %{"identifier" => identifier}

  defp observation(issue) when is_map(issue) do
    for key <- [:id, :identifier, :title, :state],
        value = Map.get(issue, key) || Map.get(issue, Atom.to_string(key)),
        into: %{},
        do: {Atom.to_string(key), value}
  end

  defp observation(_issue), do: nil

  defp run_helper(project, action, observation) do
    payload = Map.delete(project, "compatible_workflow_prompts")
    args = ["-B", project["helper"], action, Jason.encode!(payload), Jason.encode!(observation)]

    case System.cmd("python3", args, stderr_to_stdout: true) do
      {output, 0} ->
        Jason.decode(output)

      {_output, 3} when action == "inspect-recovery" ->
        {:error, :project_workspace_unprepared}

      {output, status} ->
        reason = output |> String.replace(~r/[[:cntrl:]]+/u, " ") |> String.trim() |> String.slice(0, 512)
        {:error, {:project_workspace_failed, status, reason}}
    end
  rescue
    error in ErlangError -> {:error, {:project_workspace_helper_unavailable, error.original}}
  end

  defp valid_binding?(project, observation, binding) when is_map(binding) do
    binding["identifier"] == observation["identifier"] and
      is_binary(binding["issue_id"]) and
      (is_nil(observation["id"]) or observation["id"] == binding["issue_id"]) and
      is_binary(binding["workflow_id"]) and
      registered_directory?(binding["workspace"], project["repository"], "worktrees") and
      registered_directory?(binding["artifact_folder"], project["repository"], "work")
  end

  defp valid_binding?(_project, _observation, _binding), do: false

  defp registered_directory?(path, repository, subdirectory) when is_binary(path) do
    Path.dirname(path) == Path.join([repository, ".ai", subdirectory]) and
      PathSafety.canonicalize(path) == {:ok, path} and File.dir?(path)
  end

  defp registered_directory?(_path, _repository, _subdirectory), do: false
end
