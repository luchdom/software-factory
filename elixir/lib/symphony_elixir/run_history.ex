defmodule SymphonyElixir.RunHistory do
  @moduledoc """
  Private, bounded history of observable worker activity, independent of issue cleanup.
  """

  use GenServer

  alias SymphonyElixir.{Config, OperatorScope, PathSafety, WorkflowReporting}
  alias SymphonyElixirWeb.ObservabilityPubSub

  @retention %{max_runs: 50, max_events: 1_000, max_text: 4_000}
  @max_file_bytes 8_388_608
  @kinds ~w(lifecycle message command tool checkpoint error)
  @statuses ~w(running completed failed interrupted)
  @write_error "Session history could not be saved. New activity may be missing."
  @scope_error "Project history is unavailable for this runtime."
  @simple_events %{
    turn_completed: {"lifecycle", "Turn completed", ""},
    turn_failed: {"error", "Turn failed", "See the saved checkpoint for the recovery action."},
    turn_cancelled: {"lifecycle", "Turn cancelled", ""},
    turn_input_required: {"checkpoint", "Decision needed", "The worker needs an answer before continuing."},
    approval_required: {"checkpoint", "Approval needed", "The worker needs permission before continuing."}
  }

  @spec start_link(keyword()) :: GenServer.on_start() | :ignore
  def start_link(opts \\ []) do
    if Keyword.has_key?(opts, :path) or is_integer(Config.server_port()) do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @spec start_run(map(), keyword(), GenServer.server()) :: {:ok, String.t()} | {:error, atom()}
  def start_run(issue, opts \\ [], server \\ __MODULE__) do
    id = Keyword.get_lazy(opts, :attempt_id, &WorkflowReporting.id/0)
    owner = Keyword.get(opts, :owner, self())
    scope_id = Keyword.get(opts, :scope_id, :current)
    call(server, {:start, issue, owner, id, scope_id}, {:error, :history_unavailable})
  end

  @spec runtime_scope_id() :: String.t() | nil
  def runtime_scope_id, do: scope_id(OperatorScope.current())

  @spec record(String.t() | nil, map(), GenServer.server()) :: :ok | {:error, atom()}
  def record(run_id, update, server \\ __MODULE__) do
    case normalize_update(update) do
      nil -> :ok
      event -> call(server, {:record, run_id, event}, {:error, :history_unavailable})
    end
  rescue
    ArgumentError -> {:error, :invalid_history_event}
  end

  @spec record_workflow(String.t(), map() | nil, {String.t(), String.t()} | nil, GenServer.server()) :: :ok | {:error, atom()}
  def record_workflow(run_id, workflow, observation, server \\ __MODULE__) do
    call(server, {:workflow, run_id, workflow, observation}, {:error, :history_unavailable})
  end

  @spec finish(String.t() | nil, atom(), GenServer.server()) :: :ok | {:error, atom()}
  def finish(run_id, status, server \\ __MODULE__) when status in [:completed, :failed, :interrupted] do
    call(server, {:finish, run_id, Atom.to_string(status)}, {:error, :history_unavailable})
  end

  @spec sessions(String.t(), GenServer.server()) :: map()
  def sessions(identifier, server \\ __MODULE__) do
    call(server, {:sessions, identifier}, empty_sessions("Session history is unavailable."))
  end

  @spec project_sessions(String.t(), GenServer.server()) :: map()
  def project_sessions(identifier, server \\ __MODULE__), do: project_sessions(identifier, server, :current)

  @spec project_sessions(String.t(), GenServer.server(), String.t() | :current | nil) :: map()
  def project_sessions(identifier, server, scope_id) do
    call(server, {:project_sessions, identifier, scope_id}, empty_sessions("Session history is unavailable."))
  end

  @spec events(String.t(), keyword(), GenServer.server()) :: map()
  def events(run_id, opts \\ [], server \\ __MODULE__) do
    call(server, {:events, run_id, opts}, empty_events("Session history is unavailable."))
  end

  @spec project_events(keyword(), GenServer.server()) :: map()
  def project_events(opts \\ [], server \\ __MODULE__) do
    call(server, {:project_events, opts}, empty_project_events("Session history is unavailable."))
  end

  @spec checkpoint(String.t(), String.t(), String.t(), String.t(), GenServer.server()) :: :ok | {:error, atom()}
  def checkpoint(identifier, revision, stage, next_action, server \\ __MODULE__) do
    call(server, {:checkpoint, identifier, revision, stage, next_action}, {:error, :history_unavailable})
  end

  @spec project_checkpoint(String.t(), String.t(), String.t(), String.t(), String.t(), GenServer.server()) :: :ok | {:error, atom()}
  def project_checkpoint(scope_id, issue_id, revision, stage, next_action, server \\ __MODULE__) do
    message = {:project_checkpoint, scope_id, issue_id, revision, stage, next_action}
    call(server, message, {:error, :history_unavailable})
  end

  @impl true
  def init(opts) do
    path =
      opts
      |> Keyword.get_lazy(:path, fn -> Path.join([Config.local_workspace_root(), ".symphony", "history"]) end)
      |> Path.expand()

    retention = Map.merge(@retention, Map.new(Keyword.take(opts, [:max_runs, :max_events])))
    state = %{path: path, runs: %{}, monitors: %{}, error: nil, retention: retention, instance_id: Keyword.get(opts, :instance_id, instance_id())}

    state =
      Map.merge(state, %{
        event_cursor_key: :crypto.strong_rand_bytes(32),
        scope_resolver: Keyword.get(opts, :scope_resolver, &OperatorScope.current/0)
      })

    case load_runs(state) do
      {:ok, loaded} -> {:ok, prune(loaded)}
      {:error, _} -> {:ok, %{state | error: "Session history could not be loaded safely."}}
    end
  end

  @impl true
  def handle_call({:start, issue, owner, id, scope}, _from, state) when is_pid(owner) and state.error in [nil, @write_error] do
    if valid_issue?(issue) and valid_run_id?(id) and not Map.has_key?(state.runs, id) do
      now = timestamp()

      run = %{
        id: id,
        issue_id: issue.id,
        issue_identifier: issue.identifier,
        title: safe_text(Map.get(issue, :title, "")),
        started_at: now,
        finished_at: nil,
        status: "running",
        session_id: nil,
        owner_pid: owner |> :erlang.pid_to_list() |> to_string(),
        instance_id: state.instance_id,
        checkpoint_revision: nil,
        project_scope: run_scope(scope, state),
        workflow: nil,
        event_count: 0,
        dropped_events: 0,
        events: []
      }

      run = append(run, event("lifecycle", "Run started", "", now), state.retention) |> note_storage_recovery(state)

      case persist(state.path, run) do
        :ok ->
          reference = Process.monitor(owner)
          state = %{state | runs: Map.put(state.runs, id, run), monitors: Map.put(state.monitors, reference, id), error: nil} |> prune()
          publish()
          {:reply, {:ok, id}, state}

        {:error, _} ->
          {:reply, {:error, :history_write_failed}, write_failed(state)}
      end
    else
      {:reply, {:error, :invalid_issue}, state}
    end
  end

  def handle_call({:start, _issue, _owner, _id, _scope}, _from, state), do: {:reply, {:error, :history_unavailable}, state}

  def handle_call({:record, id, entry}, _from, state) do
    case state.runs[id] do
      %{status: "running"} = run ->
        run = append(run, entry, state.retention)
        {reply, state} = save_run(state, run)
        {:reply, reply, state}

      _ ->
        {:reply, {:error, :run_unavailable}, state}
    end
  end

  def handle_call({:workflow, id, workflow, observation}, _from, state) do
    case state.runs[id] do
      %{status: "running"} = run ->
        run = %{run | workflow: workflow}

        run =
          case observation do
            {title, text} -> append(run, event("checkpoint", title, text, timestamp()), state.retention)
            nil -> run
          end

        {reply, state} = save_run(state, run)
        {:reply, reply, state}

      _ ->
        {:reply, {:error, :run_unavailable}, state}
    end
  end

  def handle_call({:finish, id, status}, _from, state) do
    {reply, state} = finish_run(state, id, status)
    {:reply, reply, state}
  end

  def handle_call({:checkpoint, identifier, revision, stage, next_action}, _from, state)
      when is_binary(revision) and byte_size(revision) <= 100 and is_binary(stage) and is_binary(next_action) do
    run = state.runs |> Map.values() |> Enum.find(&(&1.status == "running" and &1.issue_identifier == identifier))
    {reply, state} = save_checkpoint(state, run, revision, stage, next_action)
    {:reply, reply, state}
  end

  def handle_call({:checkpoint, _identifier, _revision, _stage, _next_action}, _from, state),
    do: {:reply, {:error, :invalid_checkpoint}, state}

  def handle_call({:project_checkpoint, scope_id, issue_id, revision, stage, next_action}, _from, state)
      when is_binary(scope_id) and is_binary(issue_id) and is_binary(revision) and byte_size(revision) <= 100 and
             is_binary(stage) and is_binary(next_action) do
    if scope_id(state.scope_resolver.()) == scope_id do
      run =
        state.runs
        |> Map.values()
        |> Enum.find(&(&1.status == "running" and &1.project_scope == scope_id and &1.issue_id == issue_id))

      {reply, state} = save_checkpoint(state, run, revision, stage, next_action)
      {:reply, reply, state}
    else
      {:reply, {:error, :scope_unavailable}, state}
    end
  end

  def handle_call({:project_checkpoint, _scope, _issue, _revision, _stage, _next_action}, _from, state),
    do: {:reply, {:error, :invalid_checkpoint}, state}

  def handle_call({:sessions, identifier}, _from, state) do
    {:reply, sessions_response(Map.values(state.runs), identifier, state), state}
  end

  def handle_call({:project_sessions, identifier, scope_id}, _from, state) do
    result =
      scoped_project_read(state, scope_id, empty_sessions(@scope_error), fn scope ->
        sessions_response(runs_in_project(state, scope), identifier, state)
      end)

    {:reply, result, state}
  end

  def handle_call({:events, id, opts}, _from, state) do
    result =
      case state.runs[id] do
        nil -> empty_events(state.error || "This session is no longer retained.")
        run -> page(run, opts, state.error)
      end

    {:reply, result, state}
  end

  def handle_call({:project_events, opts}, _from, state) do
    scope_id = Keyword.get(opts, :scope_id, :current)
    empty = empty_project_events(@scope_error)
    result = scoped_project_read(state, scope_id, empty, &project_event_page(state, &1, opts))
    {:reply, result, state}
  end

  @impl true
  def handle_info({:DOWN, reference, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, reference) do
      {nil, _} ->
        {:noreply, state}

      {id, monitors} ->
        {_reply, state} = finish_run(%{state | monitors: monitors}, id, "interrupted")
        {:noreply, state}
    end
  end

  defp call(server, request, fallback) do
    GenServer.call(server, request)
  catch
    :exit, _ -> fallback
  end

  defp sessions_response(runs, identifier, state) do
    sessions =
      runs
      |> Enum.filter(&(&1.issue_identifier == identifier))
      |> Enum.sort_by(&{&1.started_at, &1.id}, :desc)
      |> Enum.map(&Map.drop(&1, [:events, :owner_pid, :instance_id, :checkpoint_revision, :project_scope]))

    %{sessions: sessions, error: state.error, retention: state.retention}
  end

  defp empty_sessions(error), do: %{sessions: [], error: error, retention: @retention}

  defp run_scope(:current, state), do: scope_id(state.scope_resolver.())
  defp run_scope(scope, _state), do: scope

  defp scope_id({:ok, %{id: id}}), do: id
  defp scope_id(_missing), do: nil

  defp scoped_project_read(state, expected, unavailable, read) do
    with {:ok, %{id: id} = scope} <- state.scope_resolver.(),
         true <- expected in [:current, id],
         data = read.(scope),
         {:ok, %{id: ^id}} <- state.scope_resolver.() do
      data
    else
      _ -> unavailable
    end
  end

  defp runs_in_project(state, scope) do
    trusted_legacy? = scope.kind == :profile and state.path == Path.join([scope.root, ".symphony", "history"])

    Enum.filter(Map.values(state.runs), fn run ->
      run.project_scope == scope.id or (is_nil(run.project_scope) and trusted_legacy?)
    end)
  end

  defp valid_issue?(%{id: id, identifier: identifier}) do
    is_binary(id) and byte_size(id) in 1..200 and is_binary(identifier) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,99}\z/, identifier)
  end

  defp valid_issue?(_), do: false

  defp valid_run_id?(id), do: is_binary(id) and Regex.match?(~r/\A[A-Za-z0-9_-]{24}\z/, id)

  defp append(run, entry, retention) do
    sequence = run.event_count + 1
    entries = [Map.put(entry, :id, sequence) | run.events] |> Enum.take(retention.max_events)

    %{
      run
      | event_count: sequence,
        dropped_events: max(0, sequence - length(entries)),
        events: entries,
        session_id: Map.get(entry, :session_id) || run.session_id
    }
  end

  defp finish_run(state, id, status) do
    case state.runs[id] do
      %{status: "running"} = run ->
        now = timestamp()
        title = %{"completed" => "Run finished", "failed" => "Run failed", "interrupted" => "Run interrupted"}[status]
        workflow = if run.workflow, do: %{run.workflow | current_occurrence_id: nil}
        entry = event("lifecycle", title, "", now)
        run = append(%{run | status: status, finished_at: now, workflow: workflow}, entry, state.retention)
        state = forget_monitor(state, id)
        save_run(state, run)

      _ ->
        {:ok, state}
    end
  end

  defp forget_monitor(state, id) do
    monitors =
      Enum.reject(state.monitors, fn {reference, run_id} ->
        if run_id == id, do: Process.demonitor(reference, [:flush])
        run_id == id
      end)
      |> Map.new()

    %{state | monitors: monitors}
  end

  defp save_run(state, run) do
    run = note_storage_recovery(run, state)

    case persist(state.path, run) do
      :ok ->
        publish()
        error = if state.error == @write_error, do: nil, else: state.error
        {:ok, %{state | runs: Map.put(state.runs, run.id, run), error: error}}

      {:error, _} ->
        {{:error, :history_write_failed}, write_failed(state)}
    end
  end

  defp write_failed(state), do: %{state | error: @write_error}

  defp save_checkpoint(state, nil, _revision, _stage, _next_action), do: {:ok, state}

  defp save_checkpoint(state, run, revision, stage, next_action) do
    if newer_revision?(revision, run.checkpoint_revision || run.started_at) do
      text = safe_text("Stage: " <> stage <> "\nNext: " <> next_action)
      entry = event("checkpoint", "Checkpoint saved", text, revision)
      run = %{run | checkpoint_revision: revision} |> append(entry, state.retention)
      save_run(state, run)
    else
      {:ok, state}
    end
  end

  defp newer_revision?(revision, previous) do
    with {:ok, current, _} <- DateTime.from_iso8601(revision),
         {:ok, previous, _} <- DateTime.from_iso8601(previous) do
      DateTime.compare(current, previous) == :gt
    else
      _ -> false
    end
  end

  defp note_storage_recovery(run, %{error: @write_error} = state) do
    append(run, event("lifecycle", "History recording resumed", "Storage was unavailable. Activity during the interruption may be missing.", timestamp()), state.retention)
  end

  defp note_storage_recovery(run, _state), do: run

  defp page(run, opts, error) do
    limit = Keyword.get(opts, :limit, 50)
    limit = if is_integer(limit), do: min(200, max(1, limit)), else: 50
    before = Keyword.get(opts, :before)
    kind = Keyword.get(opts, :kind)

    matching = Enum.filter(run.events, &((not is_integer(before) or &1.id < before) and (kind not in @kinds or &1.kind == kind)))
    entries = Enum.take(matching, limit)
    next_before = if length(matching) > limit, do: List.last(entries).id

    %{events: entries, next_before: next_before, error: error, truncated: run.dropped_events > 0}
  end

  defp empty_events(error), do: %{events: [], next_before: nil, error: error, truncated: false}

  defp project_event_page(state, scope, opts) do
    filters = {
      scope.id,
      Keyword.get(opts, :issue),
      Keyword.get(opts, :issue_id),
      Keyword.get(opts, :run_id),
      Keyword.get(opts, :kind),
      Keyword.get(opts, :event_id),
      Keyword.get(opts, :search) |> project_search(),
      if(Keyword.get(opts, :sort) == :oldest, do: :oldest, else: :newest)
    }

    case open_project_cursor(Keyword.get(opts, :cursor), filters, state.event_cursor_key) do
      {:ok, boundary} ->
        select_project_events(state, runs_in_project(state, scope), filters, boundary, Keyword.get(opts, :limit, 25))

      :error ->
        empty_project_events("This event page is no longer available. Refresh the results.")
    end
  end

  defp select_project_events(state, project_runs, {_scope, issue, issue_id, run_id, kind, event_id, search, order} = filters, boundary, limit) do
    runs = scoped_runs(project_runs, issue, issue_id, run_id)
    {direction, limit} = project_page_bounds(order, limit)
    events = project_event_candidates(runs, kind, event_id, search, order, boundary)
    {page, rest} = events |> Enum.sort_by(&elem(&1, 0), direction) |> Enum.split(limit)
    cursor = if rest != [], do: sign_project_cursor(elem(List.last(page), 0), filters, state.event_cursor_key)
    error = state.error || if(run_id && runs == [], do: "This session is no longer retained.")

    %{
      events: Enum.map(page, &elem(&1, 1)),
      cursor: cursor,
      retention_gap: length(project_runs) >= state.retention.max_runs or Enum.any?(runs, &(&1.dropped_events > 0)),
      error: error
    }
  end

  defp scoped_runs(runs, issue, issue_id, run_id) do
    Enum.filter(runs, fn run ->
      (is_nil(issue) or run.issue_identifier == issue) and
        (is_nil(issue_id) or run.issue_id == issue_id) and
        (is_nil(run_id) or run.id == run_id)
    end)
  end

  defp project_page_bounds(order, limit) do
    direction = if order == :oldest, do: :asc, else: :desc
    limit = if is_integer(limit), do: min(100, max(1, limit)), else: 25
    {direction, limit}
  end

  defp project_event_candidates(runs, kind, event_id, search, order, boundary) do
    for run <- runs,
        entry <- run.events,
        is_nil(kind) or entry.kind == kind,
        is_nil(event_id) or entry.id == event_id,
        project_event_matches?(entry, run, search),
        key = {event_timestamp(entry.at), run.id, entry.id},
        after_project_boundary?(key, boundary, order),
        do: {key, Map.merge(entry, %{run_id: run.id, issue_identifier: run.issue_identifier, issue_id: run.issue_id})}
  end

  defp project_search(value) when is_binary(value), do: value |> String.slice(0, 120) |> String.trim() |> String.downcase()
  defp project_search(_), do: ""

  defp project_event_matches?(_entry, _run, ""), do: true

  defp project_event_matches?(entry, run, search) do
    Enum.any?([entry.kind, entry.title, entry.text, run.issue_identifier], &(is_binary(&1) and String.contains?(String.downcase(&1), search)))
  end

  defp after_project_boundary?(_key, nil, _order), do: true
  defp after_project_boundary?(key, boundary, :oldest), do: key > boundary
  defp after_project_boundary?(key, boundary, :newest), do: key < boundary

  defp event_timestamp(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} -> DateTime.to_unix(at, :microsecond)
      _ -> 0
    end
  end

  defp sign_project_cursor(key, filters, secret) do
    encode = :erlang.term_to_binary({key, filters})
    mac = :crypto.mac(:hmac, :sha256, secret, encode)
    Base.url_encode64(mac <> encode, padding: false)
  end

  defp open_project_cursor(nil, _filters, _secret), do: {:ok, nil}

  defp open_project_cursor(token, filters, secret) when is_binary(token) and byte_size(token) <= 2_000 do
    with {:ok, <<mac::binary-size(32), encoded::binary>>} <- Base.url_decode64(token, padding: false),
         true <- Plug.Crypto.secure_compare(mac, :crypto.mac(:hmac, :sha256, secret, encoded)),
         {key, ^filters} <- :erlang.binary_to_term(encoded, [:safe]) do
      {:ok, key}
    else
      _ -> :error
    end
  end

  defp open_project_cursor(_token, _filters, _secret), do: :error

  defp empty_project_events(error), do: %{events: [], cursor: nil, retention_gap: false, error: error}

  defp load_runs(state) do
    with :ok <- private_directory(state.path),
         {:ok, names} <- File.ls(state.path) do
      {:ok, Enum.reduce(names, state, &load_run_file/2)}
    end
  end

  defp load_run_file(name, state) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{24}\.json\z/, name) do
      case read_run(Path.join(state.path, name), Path.rootname(name), state.retention) do
        {:ok, run} ->
          state = %{state | runs: Map.put(state.runs, run.id, run)}
          recover_run(state, run)

        {:error, _} ->
          %{state | error: "Some saved sessions are unreadable and were omitted."}
      end
    else
      state
    end
  end

  defp read_run(path, id, retention) do
    with {:ok, %{type: :regular, size: size, mode: mode}} when size <= @max_file_bytes <- File.lstat(path),
         0 <- Bitwise.band(mode, 0o077),
         {:ok, text} <- File.read(path),
         {:ok, saved} <- Jason.decode(text),
         true <- valid_saved_run?(saved, id),
         true <- Enum.all?(saved["events"], &valid_saved_event?/1),
         true <- valid_event_order?(saved),
         {:ok, workflow} <- WorkflowReporting.restore(saved["workflow"]) do
      fields = ~w(id issue_id issue_identifier title started_at finished_at status session_id owner_pid instance_id checkpoint_revision event_count dropped_events project_scope)a
      run = Map.new(fields, &{&1, saved[Atom.to_string(&1)]})
      entries = Enum.map(saved["events"], &decode_event/1) |> Enum.take(retention.max_events)
      {:ok, Map.merge(run, %{workflow: workflow, events: entries, dropped_events: max(run.dropped_events, run.event_count - length(entries))})}
    else
      _ -> {:error, :invalid_history}
    end
  end

  defp valid_saved_run?(saved, id) when is_map(saved) do
    saved["id"] == id and valid_issue?(%{id: saved["issue_id"], identifier: saved["issue_identifier"]}) and
      valid_saved_metadata?(saved) and valid_saved_counts?(saved)
  end

  defp valid_saved_run?(_, _), do: false

  defp valid_saved_metadata?(saved) do
    is_binary(saved["title"]) and is_binary(saved["started_at"]) and saved["status"] in @statuses and
      Enum.all?(~w(finished_at session_id owner_pid instance_id checkpoint_revision project_scope), &(is_nil(saved[&1]) or is_binary(saved[&1])))
  end

  defp valid_saved_counts?(saved) do
    is_integer(saved["event_count"]) and saved["event_count"] >= 0 and
      is_integer(saved["dropped_events"]) and saved["dropped_events"] >= 0 and is_list(saved["events"])
  end

  defp valid_saved_event?(entry) when is_map(entry) do
    is_integer(entry["id"]) and entry["id"] > 0 and entry["kind"] in @kinds and
      is_binary(entry["at"]) and is_binary(entry["title"]) and is_binary(entry["text"]) and
      (is_nil(entry["status"]) or is_binary(entry["status"]))
  end

  defp valid_saved_event?(_), do: false

  defp valid_event_order?(saved) do
    ids = Enum.map(saved["events"], & &1["id"])
    ids == Enum.sort(Enum.uniq(ids), :desc) and Enum.all?(ids, &(&1 <= saved["event_count"]))
  end

  defp recover_run(state, %{status: "running", instance_id: instance_id} = run) when instance_id == state.instance_id do
    case live_owner(run.owner_pid) do
      nil ->
        {_reply, state} = finish_run(state, run.id, "interrupted")
        state

      owner ->
        reference = Process.monitor(owner)
        state = %{state | monitors: Map.put(state.monitors, reference, run.id)}
        entry = event("lifecycle", "History reconnected", "Recording resumed after the history service restarted. Activity during the interruption may be missing.", timestamp())
        {_reply, state} = save_run(state, append(run, entry, state.retention))
        state
    end
  end

  defp recover_run(state, run) do
    {_reply, state} = finish_run(state, run.id, "interrupted")
    state
  end

  defp live_owner(value) when is_binary(value) do
    if Regex.match?(~r/\A<\d+\.\d+\.\d+>\z/, value) do
      pid = value |> String.to_charlist() |> :erlang.list_to_pid()
      if node(pid) == node() and Process.alive?(pid), do: pid
    end
  rescue
    ArgumentError -> nil
  end

  defp live_owner(_), do: nil

  defp instance_id do
    key = {__MODULE__, :instance_id}

    :global.trans({key, self()}, fn ->
      case :persistent_term.get(key, nil) do
        nil ->
          id = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
          :persistent_term.put(key, id)
          id

        id ->
          id
      end
    end)
  end

  defp decode_event(entry) do
    Map.new(~w(id at kind title text status)a, &{&1, entry[Atom.to_string(&1)]})
  end

  defp persist(path, run) do
    destination = Path.join(path, run.id <> ".json")
    temporary = destination <> ".#{System.unique_integer([:positive])}.tmp"

    result =
      with :ok <- private_directory(path),
           :ok <- File.write(temporary, "", [:exclusive]),
           :ok <- File.chmod(temporary, 0o600),
           :ok <- File.write(temporary, Jason.encode!(run)) do
        File.rename(temporary, destination)
      end

    if result != :ok, do: File.rm(temporary)
    result
  end

  defp private_directory(path) do
    with {:ok, canonical} <- PathSafety.canonicalize(path),
         true <- canonical == Path.expand(path),
         :ok <- File.mkdir_p(path),
         {:ok, %{type: :directory}} <- File.lstat(path),
         :ok <- File.chmod(path, 0o700) do
      :ok
    else
      _ -> {:error, :unsafe_history_directory}
    end
  end

  defp prune(state) do
    completed = state.runs |> Map.values() |> Enum.reject(&(&1.status == "running")) |> Enum.sort_by(&{&1.started_at, &1.id}, :desc)
    running_count = Enum.count(state.runs, fn {_id, run} -> run.status == "running" end)
    removed = Enum.drop(completed, max(0, state.retention.max_runs - running_count))
    Enum.each(removed, &File.rm(Path.join(state.path, &1.id <> ".json")))
    %{state | runs: Map.drop(state.runs, Enum.map(removed, & &1.id))}
  end

  defp normalize_update(%{event: :session_started} = update) do
    event("lifecycle", "Codex session started", "", timestamp(Map.get(update, :timestamp)))
    |> Map.put(:session_id, safe_id(Map.get(update, :session_id)))
  end

  defp normalize_update(%{event: name} = update) when is_map_key(@simple_events, name) do
    {kind, title, text} = Map.fetch!(@simple_events, name)
    event(kind, title, text, timestamp(Map.get(update, :timestamp)))
  end

  defp normalize_update(%{event: name} = update) when name in [:tool_call_completed, :tool_call_failed] do
    status = if name == :tool_call_completed, do: "completed", else: "failed"
    tool_event(Map.get(update, :payload, %{}), status, timestamp(Map.get(update, :timestamp)))
  end

  defp normalize_update(%{event: :notification} = update) do
    notification_event(Map.get(update, :payload, %{}), timestamp(Map.get(update, :timestamp)))
  end

  defp normalize_update(_), do: nil

  defp notification_event(%{"method" => method, "params" => params}, at) when is_map(params) do
    case method do
      "item/completed" -> item_event(Map.get(params, "item", %{}), "completed", at)
      "item/started" -> item_event(Map.get(params, "item", %{}), "started", at)
      "thread/started" -> specialist_started(Map.get(params, "thread", %{}), at)
      _ -> nil
    end
  end

  defp notification_event(_, _), do: nil

  defp item_event(%{"type" => "agentMessage", "text" => text} = item, "completed", at) when is_binary(text) do
    title = if Map.get(item, "phase") == "final_answer", do: "Agent result", else: "Agent update"
    if Map.get(item, "channel") in [nil, "commentary", "final"], do: event("message", title, safe_text(text), at)
  end

  defp item_event(%{"type" => "agentMessage"} = item, "completed", at) do
    title = if item["phase"] == "final_answer", do: "Agent result", else: "Agent update"
    event("message", title, "", at)
  end

  defp item_event(%{"type" => "commandExecution"} = item, phase, at) do
    status = safe_status(Map.get(item, "status")) || phase
    exit_code = Map.get(item, "exitCode")
    outcome = if is_integer(exit_code), do: " · exit #{exit_code}", else: ""
    event("command", "Command #{phase}", command_summary(Map.get(item, "command")) <> outcome, at, status)
  end

  defp item_event(%{"type" => type} = item, phase, at) when type in ["mcpToolCall", "dynamicToolCall"] do
    event("tool", "Tool #{phase}", safe_label(Map.get(item, "tool") || Map.get(item, "toolName")), at, safe_status(Map.get(item, "status")) || phase)
  end

  defp item_event(%{"type" => "subAgentActivity", "kind" => kind} = item, _phase, at) when kind in ~w(started completed) do
    path = Map.get(item, "agentPath")
    actor = if is_binary(path) and Regex.match?(~r/\A\/root(?:\/[A-Za-z0-9_-]{1,64}){1,5}\z/, path) and safe_text(path) == path, do: path, else: "Specialist"
    event("checkpoint", "Specialist #{kind}", actor, at, kind)
  end

  defp item_event(%{"type" => type} = item, phase, at)
       when type in ["collabAgentSpawn", "collabAgentInteraction", "collabAgentToolCall", "collabAgentSpawnToolCall", "collabAgentSendMessageToolCall", "collabAgentWaitToolCall"] do
    role = Map.get(item, "agentType") || Map.get(item, "agentRole") || Map.get(item, "role")
    role = specialist_role(role) || "Specialist"
    action = Map.get(item, "tool")
    action = if action in ~w(spawnAgent sendInput resumeAgent wait closeAgent sendMessage followupTask interruptAgent listAgents), do: " · " <> action, else: ""
    event("checkpoint", "Specialist activity #{phase}", role <> action, at, phase)
  end

  defp item_event(%{"type" => "fileChange"}, phase, at), do: event("checkpoint", "File change #{phase}", "", at, phase)
  defp item_event(_, _, _), do: nil

  defp specialist_started(%{"agentRole" => role}, at) do
    if role = specialist_role(role), do: event("checkpoint", "Specialist session started", role, at)
  end

  defp specialist_started(_, _), do: nil

  defp specialist_role(role) do
    if role in ~w(planner product-manager product-designer tasker auditor dotnet nextjs-mui react qa staff-engineer code-reviewer worker explorer), do: role
  end

  defp tool_event(payload, status, at) do
    params =
      case payload do
        %{"params" => params} when is_map(params) -> params
        _ -> %{}
      end

    event("tool", "Tool #{status}", safe_label(Map.get(params, "tool") || Map.get(params, "name")), at, status)
  end

  defp event(kind, title, text, at, status \\ nil), do: %{kind: kind, title: title, text: text, at: at, status: status}

  defp command_summary(command) when is_binary(command) do
    command |> unwrap_shell() |> String.split(~r/\s+/, parts: 5, trim: true) |> command_tokens()
  end

  defp command_summary(_), do: "Command"

  defp command_tokens([program, "run", script | _]) when program in ~w(npm pnpm yarn) do
    if Regex.match?(~r/\A(?:bootstrap|verify|test|lint|build|dev|e2e|typecheck|format|coverage)(?::[a-z0-9-]+)*\z/, script),
      do: program <> " run " <> script,
      else: program <> " run"
  end

  defp command_tokens(["node", "scripts/workspace.mjs", action | _]) when action in ~w(bootstrap build dev e2e test lint verify),
    do: "node scripts/workspace.mjs " <> action

  defp command_tokens([program, verb | _]) when program in ~w(git npm pnpm yarn mix cargo dotnet) do
    if verb in ~w(status diff log show fetch checkout switch add commit push pull branch restore test lint compile build run format check clippy nextest typecheck coverage escript.build specs.check dialyzer),
      do: program <> " " <> verb,
      else: program
  end

  defp command_tokens([program | _]), do: safe_label(Path.basename(program))
  defp command_tokens(_), do: "Command"

  defp unwrap_shell(command) do
    case Regex.run(~r/\A\s*(?:\/bin\/)?(?:zsh|bash|sh)\s+-(?:lc|cl|c)\s+([\s\S]+)\z/, command, capture: :all_but_first) do
      [wrapped] ->
        wrapped = String.trim(wrapped)
        first = String.first(wrapped)

        if first in ["'", "\""] and String.last(wrapped) == first,
          do: String.slice(wrapped, 1, String.length(wrapped) - 2),
          else: wrapped

      _ ->
        command
    end
  end

  defp safe_label(value) when is_binary(value) do
    if Regex.match?(~r/\A[A-Za-z][A-Za-z0-9_.:-]{0,100}\z/, value) and safe_text(value) == value, do: value, else: "Tool"
  end

  defp safe_label(_), do: "Tool"
  defp safe_status(status) when status in ~w(inProgress completed failed declined started interrupted), do: status
  defp safe_status(_), do: nil

  defp safe_id(value) when is_binary(value) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{1,180}\z/, value), do: value
  end

  defp safe_id(_), do: nil

  @doc "Removes recognized credentials and limits the length of operator-facing text."
  @spec safe_text(term()) :: String.t()
  def safe_text(text) when is_binary(text) do
    text
    |> String.replace(~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/, "")
    |> String.replace(~r/-----BEGIN [^-]*PRIVATE KEY-----[\s\S]*?(?:-----END [^-]*PRIVATE KEY-----|\z)/, "[private key omitted]")
    |> String.replace(~r/\b(?:sk-[A-Za-z0-9_-]{12,}|gh[pousr]_[A-Za-z0-9_]{12,}|github_pat_[A-Za-z0-9_]+|lin_api_[A-Za-z0-9]+|\d{6,}:[A-Za-z0-9_-]{20,})\b/, "[credential omitted]")
    |> String.replace(~r/\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b/, "[credential omitted]")
    |> String.replace(
      ~r/^.*(?:\b(?:password|passwd|api[_ -]?key|access[_ -]?token|refresh[_ -]?token|client[_ -]?secret|authorization|token|secret)\s*[=:]|\bBearer\s+\S+|https?:\/\/[^\s\/@]+:[^\s\/@]+@).*$/im,
      "[credential-bearing line omitted]"
    )
    |> truncate_text()
  end

  def safe_text(_), do: ""

  defp truncate_text(text) when byte_size(text) <= @retention.max_text, do: text

  defp truncate_text(text) do
    marker = "\n[text shortened]"
    prefix = binary_part(text, 0, @retention.max_text - byte_size(marker)) |> valid_prefix()
    prefix <> marker
  end

  defp valid_prefix(prefix) do
    if String.valid?(prefix), do: prefix, else: valid_prefix(binary_part(prefix, 0, byte_size(prefix) - 1))
  end

  defp timestamp(%DateTime{} = time), do: DateTime.to_iso8601(time)
  defp timestamp(_), do: timestamp()
  defp timestamp, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp publish do
    ObservabilityPubSub.broadcast_update()
  rescue
    ArgumentError -> :ok
  end
end
