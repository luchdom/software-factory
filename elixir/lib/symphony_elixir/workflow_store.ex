# Modified for Software Factory.

defmodule SymphonyElixir.WorkflowStore do
  @moduledoc """
  Caches the last known good workflow and reloads it when `WORKFLOW.md` changes.
  """

  use GenServer
  require Logger

  alias SymphonyElixir.{Config, PathSafety}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Workflow

  @poll_interval_ms 1_000

  defmodule State do
    @moduledoc false

    defstruct [:path, :stamp, :workflow, :settings, :launch_root, restart_required?: false]
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec current() :: {:ok, Workflow.loaded_workflow()} | {:error, term()}
  def current do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) ->
        GenServer.call(__MODULE__, :current)

      _ ->
        Workflow.load()
    end
  end

  @spec settings() :: {:ok, Schema.t()} | {:error, term()}
  def settings do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) ->
        GenServer.call(__MODULE__, :settings)

      _ ->
        case load_state(Workflow.workflow_file_path()) do
          {:ok, %State{settings: settings}} -> {:ok, settings}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @type snapshot :: %{
          path: Path.t(),
          workflow: Workflow.loaded_workflow(),
          settings: Schema.t(),
          workspace_root: Path.t() | nil
        }

  @doc false
  @spec snapshot() :: {:ok, snapshot()} | {:error, term()}
  def snapshot do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) -> GenServer.call(pid, :snapshot)
      _ -> snapshot_from_disk()
    end
  end

  defp snapshot_from_disk do
    with {:ok, state} <- load_state(Workflow.workflow_file_path()), do: {:ok, runtime_snapshot(state)}
  end

  defp runtime_snapshot(state) do
    state
    |> Map.take([:path, :workflow, :settings])
    |> Map.put(:workspace_root, normalized_workspace_root(state))
  end

  @doc false
  @spec launch_root() :: Path.t() | :unavailable | nil
  def launch_root do
    case load_state(Workflow.workflow_file_path()) do
      {:ok, %{settings: %{tracker: %{kind: "memory"}}}} -> nil
      {:ok, state} -> canonical_root(state)
      {:error, _reason} -> :unavailable
    end
  end

  @doc false
  @spec workspace_root() :: Path.t()
  def workspace_root do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) -> GenServer.call(pid, :workspace_root)
      _ -> expand_root(Workflow.workflow_file_path(), Config.settings!().workspace.root)
    end
  end

  @doc false
  @spec workspace_settings() :: {:ok, %{settings: Schema.t(), workspace_root: Path.t()}} | {:error, term()}
  def workspace_settings do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) -> GenServer.call(pid, :workspace_settings)
      _ -> with {:ok, state} <- load_state(Workflow.workflow_file_path()), do: response(:workspace_settings, state)
    end
  end

  @spec force_reload() :: :ok | {:error, term()}
  def force_reload do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) ->
        GenServer.call(__MODULE__, :force_reload)

      _ ->
        case load_state(Workflow.workflow_file_path()) do
          {:ok, _state} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @impl true
  def init(opts) do
    root = Keyword.get(opts, :launch_root)

    with {:ok, state} <- load_state(Workflow.workflow_file_path()),
         true <- same_runtime_root?(state, root),
         :ok <- prepare_runtime_root(root) do
      schedule_poll()
      {:ok, %{state | launch_root: root}}
    else
      false -> {:stop, :workspace_root_restart_required}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(query, _from, %State{} = state) when query in [:current, :settings, :snapshot, :workspace_root, :workspace_settings] do
    state =
      case reload_state(state) do
        {:ok, next} -> next
        {:error, _reason, next} -> next
      end

    {:reply, response(query, state), state}
  end

  def handle_call(:force_reload, _from, %State{} = state) do
    case reload_state(state) do
      {:ok, new_state} ->
        {:reply, :ok, new_state}

      {:error, reason, new_state} ->
        {:reply, {:error, reason}, new_state}
    end
  end

  @impl true
  def handle_info(:poll, %State{} = state) do
    schedule_poll()

    case reload_state(state) do
      {:ok, new_state} -> {:noreply, new_state}
      {:error, _reason, new_state} -> {:noreply, new_state}
    end
  end

  defp response(:snapshot, %{restart_required?: true}), do: {:error, :workspace_root_restart_required}

  defp response(:snapshot, state) do
    if same_runtime_root?(state, state.launch_root),
      do: {:ok, runtime_snapshot(state)},
      else: {:error, :workspace_root_restart_required}
  end

  defp response(:current, state), do: {:ok, state.workflow}
  defp response(:settings, state), do: {:ok, state.settings}

  defp response(:workspace_settings, state) do
    case normalized_workspace_root(state) do
      nil -> {:error, :workspace_root_unavailable}
      root -> {:ok, %{settings: state.settings, workspace_root: root}}
    end
  end

  defp response(:workspace_root, %{launch_root: root}) when is_binary(root), do: root
  defp response(:workspace_root, state), do: expand_root(state.path, state.settings.workspace.root)

  defp normalized_workspace_root(%{launch_root: root}) when is_binary(root), do: root

  defp normalized_workspace_root(state) do
    case canonical_root(state) do
      :unavailable -> nil
      root -> root
    end
  end

  defp expand_root(path, root), do: Path.expand(root, Path.dirname(Path.expand(path)))

  defp canonical_root(state) do
    case PathSafety.canonicalize(expand_root(state.path, state.settings.workspace.root)) do
      {:ok, root} -> root
      {:error, _reason} -> :unavailable
    end
  end

  # The launch owns this root before a worker or private store can bind to it.
  defp prepare_runtime_root(nil), do: :ok
  defp prepare_runtime_root(root), do: File.mkdir_p(root)

  defp same_runtime_root?(_state, nil), do: true
  defp same_runtime_root?(state, root), do: is_binary(root) and canonical_root(state) == root

  defp schedule_poll do
    Process.send_after(self(), :poll, @poll_interval_ms)
  end

  # A project process keeps its launch-time board, policy, credentials and checkout together.
  defp reload_state(%State{settings: %{project: project}} = state) when is_map(project), do: {:ok, state}

  defp reload_state(%State{} = state) do
    path = Workflow.workflow_file_path()

    if path != state.path do
      reload_path(path, state)
    else
      reload_current_path(path, state)
    end
  end

  defp reload_path(path, state) do
    case load_state(path) do
      {:ok, %State{settings: %{project: project}}} when is_map(project) ->
        {:error, :project_profile_requires_restart, state}

      {:ok, new_state} ->
        if same_runtime_root?(new_state, state.launch_root) do
          {:ok, %{new_state | launch_root: state.launch_root}}
        else
          {:error, :workspace_root_restart_required, %{state | restart_required?: true}}
        end

      {:error, reason} ->
        log_reload_error(path, reason)
        {:error, reason, state}
    end
  end

  defp reload_current_path(path, state) do
    case current_stamp(path) do
      {:ok, stamp} when stamp == state.stamp ->
        {:ok, %{state | restart_required?: false}}

      {:ok, _stamp} ->
        reload_path(path, state)

      {:error, reason} ->
        log_reload_error(path, reason)
        {:error, reason, state}
    end
  end

  defp load_state(path) do
    with {:ok, workflow} <- Workflow.load(path),
         {:ok, settings} <- Schema.parse(workflow.config),
         :ok <- Config.validate_settings(settings),
         {:ok, stamp} <- current_stamp(path) do
      {:ok, %State{path: path, stamp: stamp, workflow: workflow, settings: settings}}
    else
      {:error, reason} ->
        {:error, reason}
    end
  end

  defp current_stamp(path) when is_binary(path) do
    with {:ok, stat} <- File.stat(path, time: :posix),
         {:ok, content} <- File.read(path) do
      {:ok, {stat.mtime, stat.size, :erlang.phash2(content)}}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp log_reload_error(path, reason) do
    Logger.error("Failed to reload workflow path=#{path} reason=#{inspect(reason)}; keeping last known good configuration")
  end
end
