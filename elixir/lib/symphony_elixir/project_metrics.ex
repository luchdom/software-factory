defmodule SymphonyElixir.ProjectMetrics do
  @moduledoc """
  Checkpoints recorded Codex usage and runtime outcomes in the bound project's private state.
  The scheduler supplies authorized thread lifetimes and original host observation times.
  """

  use GenServer

  alias SymphonyElixir.{Config, PathSafety}
  alias SymphonyElixir.ProjectMetrics.Snapshot
  alias SymphonyElixirWeb.ObservabilityPubSub

  @pulse_ms 30_000
  @baselines [:fresh, :continued, :unknown, :unsupported]
  @outcomes [:completed, :failed, :interrupted]

  @type thread_scope :: String.t() | {String.t(), String.t()}
  @type baseline :: :fresh | :continued | :unknown | :unsupported
  @type result :: :ok | {:error, atom()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc false
  @spec now(GenServer.server()) :: DateTime.t()
  def now(server \\ __MODULE__), do: call(server, :now, DateTime.utc_now())

  @spec start_attempt(map(), DateTime.t(), GenServer.server()) :: result()
  def start_attempt(binding, at, server \\ __MODULE__), do: change(server, {:start, binding}, at)

  @spec bind_thread(String.t(), thread_scope(), baseline(), DateTime.t(), GenServer.server()) :: result()
  def bind_thread(attempt_id, thread, baseline, at, server \\ __MODULE__), do: change(server, {:bind, attempt_id, thread, baseline}, at)

  @spec observe(String.t(), thread_scope(), baseline(), map(), DateTime.t(), GenServer.server()) :: result()
  def observe(attempt_id, thread, baseline, total, at, server \\ __MODULE__), do: change(server, {:observe, attempt_id, thread, baseline, total}, at)

  @spec activity(String.t(), DateTime.t(), GenServer.server()) :: result()
  def activity(attempt_id, at, server \\ __MODULE__), do: change(server, {:activity, attempt_id}, at)

  @spec gap(String.t(), DateTime.t(), GenServer.server()) :: result()
  def gap(attempt_id, at, server \\ __MODULE__), do: change(server, {:gap, attempt_id}, at)

  @spec finish_attempt(String.t(), :completed | :failed | :interrupted, DateTime.t(), GenServer.server()) :: result()
  def finish_attempt(attempt_id, outcome, at, server \\ __MODULE__), do: change(server, {:finish, attempt_id, outcome}, at)

  @doc false
  @spec checkpoint(GenServer.server()) :: result()
  def checkpoint(server \\ __MODULE__), do: call(server, :checkpoint, {:error, :collector_unavailable})

  @spec health(GenServer.server()) :: map()
  def health(server \\ __MODULE__), do: call(server, :health, Snapshot.health(nil, :collector_unavailable))

  @spec window(7 | 14, GenServer.server()) :: map()
  def window(days, server \\ __MODULE__) when days in [7, 14] do
    case call(server, {:window, days}, nil) do
      nil -> Snapshot.window(nil, :collector_unavailable, days, DateTime.to_unix(DateTime.utc_now(), :microsecond))
      view -> view
    end
  end

  @impl true
  def init(opts) do
    {project, path} = project_store(opts)

    state = %{
      path: path,
      project: project,
      clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
      pulse_ms: Keyword.get(opts, :pulse_ms, @pulse_ms),
      session: Keyword.get_lazy(opts, :session_id, &session_id/0),
      saved: nil,
      pending: nil,
      span_start: nil,
      error: :unbound_project
    }

    {:ok, boot(state)}
  end

  @impl true
  def handle_call(:now, _from, state), do: {:reply, state.clock.(), state}
  def handle_call(:health, _from, state), do: {:reply, Snapshot.health(state.saved, state.error), state}

  def handle_call({:window, days}, _from, state) do
    {:reply, Snapshot.window(state.saved, state.error, days, clock_time(state)), state}
  end

  def handle_call(:checkpoint, _from, state) do
    {reply, state} = checkpoint_state(state)
    {:reply, reply, state}
  end

  def handle_call({:change, _event, _at}, _from, %{pending: nil} = state), do: {:reply, {:error, state.error}, state}

  def handle_call({:change, event, at}, {caller, _tag}, state) do
    {reply, state} =
      if at >= 0 and at <= clock_time(state) do
        apply_change(change_snapshot(event, at, caller, state), state)
      else
        {{:error, :invalid_timestamp}, state}
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_info(:checkpoint, state) do
    {_reply, state} = checkpoint_state(state)
    {:noreply, schedule_checkpoint(state)}
  end

  defp project_store(opts) do
    case Keyword.fetch(opts, :path) do
      {:ok, path} -> {Keyword.fetch!(opts, :project_id), Path.expand(path)}
      :error -> configured_store()
    end
  end

  defp configured_store do
    case Config.settings() do
      {:ok, %{project: %{"id" => id, "state_root" => root}}} -> {id, Path.join([root, ".symphony", "project-metrics.json"])}
      _ -> {nil, nil}
    end
  end

  defp boot(%{path: nil} = state), do: state

  defp boot(state) do
    now = clock_time(state)

    case load(state.path, state.project) do
      {:ok, saved} ->
        pending = Snapshot.recover(saved, state.session, now, true)
        {_result, state} = commit(%{state | saved: saved, pending: pending, error: nil}, pending)
        schedule_checkpoint(state)

      :missing ->
        pending = Snapshot.new(state.project, now)
        {_result, state} = commit(%{state | pending: pending, error: nil}, pending)
        schedule_checkpoint(state)

      :invalid ->
        %{state | error: :load_failed}
    end
  end

  defp apply_change({:ok, pending, reply}, state) do
    case commit(state, pending) do
      {:ok, state} -> {reply, state}
      {error, state} -> {error, state}
    end
  end

  defp apply_change(:unchanged, %{error: :write_failed} = state), do: checkpoint_state(state)
  defp apply_change(:unchanged, state), do: {:ok, state}
  defp apply_change({:error, _code} = error, state), do: {error, state}

  defp change_snapshot({:start, %{id: id, project_id: project, issue_id: issue} = binding}, at, caller, %{project: project} = state) do
    if Snapshot.valid_id?(id) and Snapshot.valid_id?(issue) do
      owner = Map.get(binding, :worker_pid) || caller
      Snapshot.start_attempt(state.pending, id, issue, owner, state.session, at)
    else
      {:error, :invalid_attempt}
    end
  end

  defp change_snapshot({:start, _binding}, _at, _caller, _state), do: {:error, :wrong_project}

  defp change_snapshot({:bind, id, thread, baseline}, at, _caller, state) when baseline in @baselines do
    with {:ok, scope} <- scope_key(thread) do
      Snapshot.bind_thread(state.pending, id, scope, Atom.to_string(baseline), at)
    end
  end

  defp change_snapshot({:observe, id, thread, baseline, total}, at, _caller, state) when baseline in @baselines do
    with {:ok, scope} <- scope_key(thread) do
      Snapshot.observe(state.pending, id, scope, usage(total), at)
    end
  end

  defp change_snapshot({:activity, id}, at, _caller, state), do: Snapshot.activity(state.pending, id, at)
  defp change_snapshot({:gap, id}, at, _caller, state), do: Snapshot.gap(state.pending, id, at)

  defp change_snapshot({:finish, id, status}, at, _caller, state) when status in @outcomes do
    Snapshot.finish_attempt(state.pending, id, Atom.to_string(status), at)
  end

  defp change_snapshot(_event, _at, _caller, _state), do: {:error, :invalid_observation}

  defp checkpoint_state(%{pending: nil} = state), do: {{:error, state.error}, state}

  defp checkpoint_state(state) do
    pending = Snapshot.recover(state.pending, state.session, clock_time(state), false)
    commit(state, pending)
  end

  defp schedule_checkpoint(%{pulse_ms: nil} = state), do: state

  defp schedule_checkpoint(state) do
    Process.send_after(self(), :checkpoint, state.pulse_ms)
    state
  end

  defp commit(state, pending) do
    now = clock_time(state)
    data = Snapshot.advance(pending, state.span_start, now)

    case save(state.path, data) do
      :ok ->
        publish(state)
        {:ok, %{state | saved: data, pending: data, span_start: data["coverage_through"], error: nil}}

      {:error, _reason} ->
        if state.error != :write_failed, do: publish(state)
        pending = Snapshot.failed_write(pending, now)
        {{:error, :write_failed}, %{state | pending: pending, span_start: nil, error: :write_failed}}
    end
  end

  defp publish(state) do
    if state.pulse_ms, do: ObservabilityPubSub.broadcast_update()
  end

  defp clock_time(state), do: state.clock.() |> DateTime.to_unix(:microsecond)

  defp scope_key({thread, generation} = scope) do
    if Snapshot.valid_id?(thread) and Snapshot.valid_id?(generation) do
      {:ok, {digest(thread), digest(scope)}}
    else
      {:error, :invalid_thread}
    end
  end

  defp scope_key(thread) do
    if Snapshot.valid_id?(thread) do
      hash = digest(thread)
      {:ok, {hash, hash}}
    else
      {:error, :invalid_thread}
    end
  end

  defp digest(scope), do: :crypto.hash(:sha256, :erlang.term_to_binary(scope, [:deterministic])) |> Base.encode16(case: :lower)

  defp usage(%{"inputTokens" => input, "outputTokens" => output}), do: usage(%{input_tokens: input, output_tokens: output})

  defp usage(%{input_tokens: input, output_tokens: output}) when is_integer(input) and input >= 0 and is_integer(output) and output >= 0,
    do: [input, output]

  defp usage(_total), do: nil

  defp change(server, event, %DateTime{} = at), do: call(server, {:change, event, DateTime.to_unix(at, :microsecond)}, {:error, :collector_unavailable})
  defp change(_server, _event, _at), do: {:error, :invalid_timestamp}

  defp call(server, message, default) do
    GenServer.call(server, message)
  catch
    :exit, _reason -> default
  end

  defp load(path, project) do
    with {:ok, ^path} <- PathSafety.canonicalize(path),
         {:ok, %File.Stat{type: :regular, mode: mode}} <- File.lstat(path),
         0 <- Bitwise.band(mode, 0o077),
         {:ok, content} <- File.read(path),
         {:ok, saved} <- Jason.decode(content),
         true <- Snapshot.valid?(saved, project) do
      {:ok, saved}
    else
      {:error, :enoent} -> :missing
      _ -> :invalid
    end
  end

  defp save(path, data) do
    directory = Path.dirname(path)
    temporary = path <> ".#{random_id()}.tmp"

    result =
      with {:ok, ^directory} <- PathSafety.canonicalize(directory),
           :ok <- File.mkdir_p(directory),
           {:ok, %File.Stat{type: :directory}} <- File.lstat(directory),
           :ok <- File.chmod(directory, 0o700),
           :ok <- File.write(temporary, "", [:exclusive]),
           :ok <- File.chmod(temporary, 0o600),
           :ok <- File.write(temporary, Jason.encode!(data), [:sync]) do
        File.rename(temporary, path)
      else
        _ -> {:error, :unsafe_or_unwritable_store}
      end

    if result != :ok, do: File.rm(temporary)
    result
  end

  defp session_id do
    key = {__MODULE__, :session_id}

    :global.trans({key, self()}, fn ->
      case :persistent_term.get(key, nil) do
        nil ->
          id = random_id()
          :persistent_term.put(key, id)
          id

        id ->
          id
      end
    end)
  end

  defp random_id, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
end
