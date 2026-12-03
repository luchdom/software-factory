defmodule SymphonyElixir.OperatorBoard do
  @moduledoc """
  Project workpads remain visible after a worker has left the runtime.
  """

  use GenServer

  alias SymphonyElixir.{BoardQueue, Config, HttpServer, ManagedProject}
  alias SymphonyElixir.Linear.Client
  alias SymphonyElixir.{OperatorDecision, OperatorOperations, OperatorScope, OperatorTelegram}
  alias SymphonyElixir.{OperatorVerification, Orchestrator, PathSafety}
  alias SymphonyElixir.Project
  alias SymphonyElixir.RunHistory
  alias SymphonyElixirWeb.ObservabilityPubSub

  @query """
  query SymphonyOperatorBoard($projectSlug: String!, $after: String) {
    issues(filter: {project: {slugId: {eq: $projectSlug}}}, first: 50, after: $after) {
      nodes {
        id identifier title url updatedAt priority
        state { name type }
        labels(first: 100) { nodes { name } pageInfo { hasNextPage } }
        projectMilestone { id name targetDate sortOrder }
        inverseRelations(first: 50) {
          nodes { type issue { id identifier url state { name type } } }
          pageInfo { hasNextPage }
        }
        comments(first: 50) {
          nodes { id body updatedAt }
          pageInfo { hasNextPage endCursor }
        }
      }
      pageInfo { hasNextPage endCursor }
    }
  }
  """

  @checkpoint_query """
  query SymphonyOperatorIssue($id: String!) {
    issue(id: $id) {
      id identifier updatedAt project { slugId } state { id name type }
      team { states { nodes { id name } } }
      inverseRelations(first: 50) {
        nodes { type issue { id identifier state { name type } } }
        pageInfo { hasNextPage }
      }
      comments(first: 50) { nodes { id body updatedAt } pageInfo { hasNextPage } }
    }
  }
  """

  @spec start_link(keyword()) :: GenServer.on_start() | :ignore
  def start_link(opts \\ []) do
    if HttpServer.operator_enabled?() or Keyword.has_key?(opts, :fetch) do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @spec snapshot(GenServer.server()) :: map()
  def snapshot(server \\ __MODULE__) do
    GenServer.call(server, :snapshot)
  catch
    :exit, _ -> unavailable_snapshot()
  end

  @spec snapshot_for(String.t() | :memory | nil, GenServer.server()) :: map()
  def snapshot_for(scope_id, server \\ __MODULE__) do
    with true <- not is_nil(scope_id),
         %{scope_id: ^scope_id} = board <- snapshot(server),
         ^scope_id <- OperatorScope.observation_id() do
      board
    else
      _ -> unavailable_snapshot()
    end
  end

  defp unavailable_snapshot do
    %{scope_id: nil, issues: [], updated_at: nil, error: "Project board unavailable", refreshing: false}
  end

  @spec refresh(GenServer.server()) :: :ok
  def refresh(server \\ __MODULE__) do
    GenServer.cast(server, :refresh)
  end

  @spec verify(String.t(), GenServer.server()) :: :ok | {:error, atom()}
  def verify(issue_id, server \\ __MODULE__), do: mutation(server, {:verify, issue_id})

  @spec verify_checkpoint(String.t(), String.t(), :await | {:background, :browser | :telegram}, String.t() | nil) ::
          :ok | {:ok, map()} | {:error, atom()}
  def verify_checkpoint(issue_id, revision, mode, expected_scope \\ nil) do
    case mode do
      :await -> mutation(__MODULE__, {:verify, issue_id, revision, :await, expected_scope}, :verification_interrupted)
      {:background, source} -> mutation(__MODULE__, {:verify, issue_id, revision, source, expected_scope})
    end
  end

  @spec continue_intake(GenServer.server(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def continue_intake(orchestrator, server \\ __MODULE__), do: mutation(server, {:continue_intake, orchestrator})

  @spec scoped_continue_intake(GenServer.server(), String.t()) :: {:ok, map()} | {:error, term()}
  def scoped_continue_intake(orchestrator, scope),
    do: mutation(__MODULE__, {:continue_intake, orchestrator, %{"expected_scope" => scope}})

  defp mutation(server, call, interrupted \\ :operator_call_unconfirmed) do
    if SymphonyElixir.Config.external_observer?(),
      do: {:error, :externally_managed},
      else: GenServer.call(server, call, :infinity)
  catch
    :exit, {:noproc, _} -> {:error, :operator_board_unavailable}
    :exit, _ -> {:error, interrupted}
  end

  @impl true
  def init(opts) do
    send(self(), :refresh)

    {:ok,
     %{
       issues: [],
       scope_id: OperatorScope.observation_id(),
       updated_at: nil,
       error: nil,
       task: nil,
       refresh_timer: nil,
       verification: nil,
       verification_error: nil,
       verification_code: nil,
       checkpoint_query: Keyword.get(opts, :checkpoint_query),
       fetch: Keyword.get(opts, :fetch),
       interval: Keyword.get(opts, :interval, 30_000)
     }}
  end

  @impl true
  def handle_call(:snapshot, _from, state) do
    scope_id = OperatorScope.observation_id()
    if state.scope_id != scope_id, do: send(self(), :refresh)
    state = switch_scope(state, scope_id)
    verification = scoped_verification(state.verification, scope_id)

    snapshot =
      state
      |> Map.take([:scope_id, :issues, :updated_at, :error, :verification_error, :verification_code])
      |> Map.put(:refreshing, state.task != nil)
      |> Map.put(:verifying, verification != nil)
      |> Map.put(:verifying_issue, verification && verification.issue_id)

    {:reply, snapshot, state}
  end

  def handle_call({:verify, id}, from, state), do: handle_call({:verify, id, nil, :browser, nil}, from, state)

  def handle_call({:verify, id, revision, notify, expected_scope}, from, %{verification: nil, error: nil} = state) do
    with :ok <- ManagedProject.authorize(),
         :ok <- board_admission(state, expected_scope) do
      start_verification(id, revision, notify, expected_scope, from, state)
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:verify, _id, _revision, _notify, _scope}, _from, state),
    do: {:reply, {:error, :verification_busy_or_board_unavailable}, state}

  def handle_call({:continue_intake, orchestrator}, from, state),
    do: handle_call({:continue_intake, orchestrator, %{}}, from, state)

  def handle_call({:continue_intake, orchestrator, params}, _from, %{verification: nil, error: nil, updated_at: updated_at} = state)
      when is_binary(updated_at) do
    result =
      with :ok <- board_admission(state, params["expected_scope"]) do
        Orchestrator.operator_control(orchestrator, :continue_intake, params)
      end

    {:reply, result, state}
  end

  def handle_call({:continue_intake, _orchestrator, _params}, _from, state),
    do: {:reply, {:error, :verification_busy_or_board_unavailable}, state}

  def handle_call({:resume_target, id, revision, note, {_, scope} = admission}, from, state) do
    case {board_admission(state, scope), Enum.find(state.issues, &(&1.id == id))} do
      {:ok, %{revision: ^revision} = item} ->
        handle_call({:resume, item, note, state.checkpoint_query, admission}, from, state)

      {:ok, nil} ->
        {:reply, {:error, :not_found}, state}

      {:ok, _item} ->
        {:reply, {:error, :stale_target}, state}

      {error, _item} ->
        {:reply, error, state}
    end
  end

  def handle_call({:resume, item, note, query}, from, state),
    do: handle_call({:resume, item, note, query, {:interactive, nil}}, from, state)

  def handle_call({:resume, item, note, query, admission}, _from, %{verification: nil, error: nil} = state) do
    {:reply, resume_checkpoint(item, note, query, admission), state}
  end

  def handle_call({:resume, _item, _note, _query, _admission}, _from, state),
    do: {:reply, {:error, :verification_busy_or_board_unavailable}, state}

  def handle_call(
        {:requeue_review, %{id: id, revision: revision} = target, held_at, note, query},
        _from,
        %{verification: nil, error: nil} = state
      ) do
    scope = target[:expected_scope]

    result =
      case {board_admission(state, scope), Enum.find(state.issues, &(&1.id == id))} do
        {:ok, %{revision: ^revision} = item} -> requeue_reviewed_work(item, held_at, note, query, scope)
        {:ok, nil} -> {:error, :not_found}
        {:ok, _item} -> {:error, :review_hold_changed}
        {error, _item} -> error
      end

    {:reply, result, state}
  end

  def handle_call({:requeue_review, _, _, _, _}, _from, state),
    do: {:reply, {:error, :verification_busy_or_board_unavailable}, state}

  defp start_verification(id, revision, notify, expected_scope, from, state) do
    item = Enum.find(state.issues, &(&1.id == id))

    case {OperatorVerification.available?(), item, Orchestrator.snapshot()} do
      {false, _, _} ->
        {:reply, {:error, :host_verification_unconfigured}, state}

      {true, nil, _} ->
        {:reply, {:error, :not_found}, state}

      {true, %{revision: current}, _} when not is_nil(revision) and revision != current ->
        {:reply, {:error, :stale_target}, state}

      {true, %{workspace: workspace}, %{running: [], operator: %{paused: true, error: nil}}}
      when is_binary(workspace) ->
        task =
          Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn ->
            verify_current(item, state.checkpoint_query, expected_scope)
          end)

        recipient = if notify == :await, do: from, else: notify
        verification = %{ref: task.ref, issue_id: id, identifier: item.identifier, notify: recipient, scope_id: state[:scope_id]}
        ObservabilityPubSub.broadcast_update()
        state = %{state | verification: verification, verification_error: nil, verification_code: nil}
        if notify == :await, do: {:noreply, state}, else: {:reply, :ok, state}

      _ ->
        {:reply, {:error, :pause_intake_and_stop_active_runs_first}, state}
    end
  end

  defp board_admission(_state, nil), do: :ok
  defp board_admission(%{scope_id: scope}, scope), do: :ok
  defp board_admission(_state, _scope), do: {:error, :scope_unavailable}

  @impl true
  def handle_cast(:refresh, state), do: handle_info(:refresh, state)

  @impl true
  def handle_info(:refresh, state) do
    {scope_id, tracker} = fetch_context()
    state = switch_scope(state, scope_id)
    {:noreply, start_refresh(state, scope_id, tracker)}
  end

  def handle_info({reference, result}, %{task: %{ref: reference, scope_id: scope_id}} = state) do
    Process.demonitor(reference, [:flush])
    {:noreply, finish_refresh(%{state | task: nil}, scope_id, result)}
  end

  def handle_info({reference, result}, %{verification: %{ref: reference}} = state) do
    Process.demonitor(reference, [:flush])
    finish_verification(result, state)
  end

  def handle_info({:DOWN, reference, :process, _pid, _reason}, %{verification: %{ref: reference}} = state) do
    finish_verification({:error, :verification_crashed}, state)
  end

  def handle_info({:DOWN, reference, :process, _pid, _reason}, %{task: %{ref: reference, scope_id: scope_id}} = state) do
    {:noreply, finish_refresh(%{state | task: nil}, scope_id, :crashed)}
  end

  def handle_info({reference, _result}, state) when is_reference(reference), do: {:noreply, state}
  def handle_info({:DOWN, reference, :process, _pid, _reason}, state) when is_reference(reference), do: {:noreply, state}

  defp scoped_verification(%{scope_id: scope_id} = verification, scope_id), do: verification
  defp scoped_verification(_verification, _scope_id), do: nil

  defp switch_scope(%{scope_id: scope_id} = state, scope_id), do: state

  defp switch_scope(state, scope_id) do
    if state.task, do: Task.shutdown(state.task.task, :brutal_kill)
    if state.refresh_timer, do: Process.cancel_timer(state.refresh_timer)

    %{
      state
      | scope_id: scope_id,
        issues: [],
        updated_at: nil,
        error: nil,
        task: nil,
        refresh_timer: nil,
        verification_error: nil,
        verification_code: nil
    }
  end

  defp fetch_context do
    case OperatorScope.capture() do
      {:ok, scope, tracker} -> {scope.id, tracker}
      {:error, :scope_unavailable} -> {OperatorScope.observation_id(), nil}
    end
  end

  defp start_refresh(%{task: %{} = _task} = state, _scope_id, _tracker), do: state

  defp start_refresh(state, nil, _tracker) do
    state = %{state | error: "Project board scope unavailable"}
    plan_refresh(state)
  end

  defp start_refresh(state, scope_id, tracker) do
    if state.refresh_timer, do: Process.cancel_timer(state.refresh_timer)
    fun = state.fetch || fn -> fetch_bound_project(tracker) end
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fun)
    %{state | task: %{task: task, ref: task.ref, scope_id: scope_id}, refresh_timer: nil}
  end

  defp finish_refresh(state, scope_id, result) do
    case OperatorScope.observation_id() do
      ^scope_id ->
        state |> accept_refresh(scope_id, result) |> plan_refresh()

      current ->
        send(self(), :refresh)
        switch_scope(state, current)
    end
  end

  defp accept_refresh(state, scope_id, {:ok, issues}) do
    issues = issues |> Enum.map(&keep_scoped_receipt(&1, scope_id)) |> include_runtime_blockers(scope_id)

    if OperatorScope.observation_id() == scope_id do
      record_checkpoints(scope_id, issues)
      OperatorTelegram.notify_scoped(scope_id, issues)
      ObservabilityPubSub.broadcast_update()
      %{state | issues: issues, updated_at: DateTime.to_iso8601(DateTime.utc_now()), error: nil}
    else
      send(self(), :refresh)
      switch_scope(state, OperatorScope.observation_id())
    end
  end

  defp accept_refresh(state, _scope_id, {:error, _}) do
    ObservabilityPubSub.broadcast_update()
    %{state | error: "Linear refresh failed; displayed checkpoints may be stale. Actions are disabled."}
  end

  defp accept_refresh(state, _scope_id, :crashed) do
    ObservabilityPubSub.broadcast_update()
    %{state | error: "Project refresh failed; actions are disabled."}
  end

  defp keep_scoped_receipt(%{verification: %{"scope" => scope}} = item, scope), do: item

  defp keep_scoped_receipt(%{verification: %{}} = item, scope) when is_binary(scope),
    do: %{item | verification: nil}

  defp keep_scoped_receipt(item, _scope), do: item

  defp plan_refresh(state) do
    if state.refresh_timer, do: Process.cancel_timer(state.refresh_timer)
    %{state | refresh_timer: Process.send_after(self(), :refresh, state.interval)}
  end

  defp record_checkpoints(scope_id, issues) when is_binary(scope_id) do
    Enum.each(issues, fn item ->
      RunHistory.project_checkpoint(scope_id, item.id, item[:workpad_updated_at], item[:stage], item[:next_action])
    end)
  end

  defp record_checkpoints(_scope, _issues), do: :ok

  @impl true
  def format_status(status), do: status |> Map.replace(:state, :redacted) |> Map.replace(:message, :redacted)

  defp verify_current(item, unbound_query, expected_scope) do
    with {:ok, scope, tracker} <- capture_checkpoint_scope(expected_scope),
         query = checkpoint_query(unbound_query, tracker),
         {:ok, issue} <- read_checkpoint(item.id, query),
         true <- same_checkpoint?(issue, item, scope.tracker_project),
         {:ok, ^scope} <- OperatorScope.current(),
         true <- item.workspace == workspace_path(item) do
      OperatorVerification.run(item, scope: scope)
    else
      {:error, :checkpoint_unavailable} -> {:error, :verification_busy_or_board_unavailable}
      false -> {:error, :stale_target}
      _ -> {:error, :scope_unavailable}
    end
  end

  defp finish_verification(result, state) do
    verification = state.verification
    current? = verification.scope_id == OperatorScope.observation_id()
    notify_verifier(verification, result, current?)
    send(self(), :refresh)
    ObservabilityPubSub.broadcast_update()
    {:noreply, verification_result(state, result, current?)}
  end

  defp notify_verifier(%{notify: {_pid, _tag} = from}, result, false), do: GenServer.reply(from, result)
  defp notify_verifier(_verification, _result, false), do: :ok

  defp notify_verifier(verification, result, true) do
    case verification.notify do
      {_pid, _tag} = from -> GenServer.reply(from, result)
      source -> OperatorOperations.verification_finished(source, verification.issue_id, result)
    end

    OperatorTelegram.verification_finished(verification.scope_id, verification.identifier, result)
  end

  defp verification_result(state, _result, false), do: %{state | verification: nil}
  defp verification_result(state, {:ok, _}, true), do: %{state | verification: nil, verification_error: nil, verification_code: nil}

  defp verification_result(state, {:error, code}, true),
    do: %{state | verification: nil, verification_error: state.verification.issue_id, verification_code: code}

  @spec fetch_project() :: {:ok, [map()]} | {:error, term()}
  def fetch_project, do: fetch_bound_project(Config.settings!().tracker)

  @spec fetch_project((String.t(), map() -> term())) :: {:ok, [map()]} | {:error, term()}
  def fetch_project(query) do
    fetch_project_with(query, Config.settings!().tracker)
  end

  defp fetch_bound_project(tracker) do
    fetch_project_with(fn query, vars -> Client.graphql(query, vars, tracker_settings: tracker) end, tracker)
  end

  defp fetch_project_with(query, %{kind: "linear", project_slug: slug}) do
    fetch_pages(query, slug, nil, [], [])
  end

  defp fetch_project_with(_query, _tracker), do: {:error, :operator_board_requires_linear}

  defp fetch_pages(query, slug, cursor, issues, seen) do
    variables = %{"projectSlug" => slug, "after" => cursor}

    with {:ok, %{"data" => %{"issues" => %{"nodes" => nodes, "pageInfo" => info}}}} <- query.(@query, variables),
         true <- is_list(nodes) do
      issues = issues ++ Enum.map(nodes, &work_item/1)

      next_page(info, query, slug, issues, seen)
    else
      _ -> {:error, :project_read_failed}
    end
  end

  defp next_page(%{"hasNextPage" => true, "endCursor" => next}, query, slug, issues, seen) do
    if is_binary(next) and next not in seen do
      fetch_pages(query, slug, next, issues, [next | seen])
    else
      {:error, :invalid_pagination}
    end
  end

  defp next_page(_info, _query, _slug, issues, _seen), do: {:ok, Enum.sort_by(issues, &{!&1.attention, &1.identifier})}

  @spec work_item(map()) :: map()
  def work_item(issue) do
    workpad = latest_workpad(issue)
    body = workpad["body"] || ""
    stage = current_stage(body)
    blocker = current_blocker(body)
    state = get_in(issue, ["state", "name"]) || "Unknown"
    parked = get_in(issue, ["state", "type"]) == "backlog"
    waiting = Regex.match?(~r/blocked|waiting|decision required|approval required/i, stage || "")

    {decision, decision_error} = parsed_decision(body)
    evidence = workspace_binding(%{id: issue["id"], identifier: issue["identifier"]}, body)

    %{
      id: issue["id"],
      identifier: issue["identifier"],
      title: issue["title"],
      url: safe_linear_url(issue["url"]),
      state: state,
      state_type: get_in(issue, ["state", "type"]),
      priority: issue["priority"] || 0,
      milestone: milestone(issue["projectMilestone"]),
      dependencies: dependencies(issue),
      dependencies_incomplete: get_in(issue, ["inverseRelations", "pageInfo", "hasNextPage"]) == true,
      revision: issue["updatedAt"],
      workpad: body,
      workpad_id: workpad["id"],
      workpad_updated_at: workpad["updatedAt"],
      stage: stage,
      decision_status: decision_status(body),
      decision: decision,
      decision_error: decision_error,
      attention: parked and (waiting or blocker != nil),
      comments_incomplete: incomplete_comments?(issue),
      blocker: blocker,
      move_blocker: BoardQueue.blocker(issue, body, Config.settings!().tracker.terminal_states),
      host_receipt_required: host_receipt_required?(body),
      next_action: current_next_action(body),
      workspace: evidence["workspace"],
      artifacts: artifact_names(evidence["artifact_folder"]),
      verification: OperatorVerification.receipt_for_binding(evidence)
    }
  end

  defp parsed_decision(body) do
    case OperatorDecision.parse(body) do
      {:ok, decision} -> {decision, nil}
      {:error, reason} -> {nil, reason}
      :none -> {nil, nil}
    end
  end

  defp current_stage(body), do: field(body, "Stage") || heading_value(body, "Current checkpoint")

  defp current_blocker(body),
    do: section(body, "Durable capability blocker") || section(body, "Blocker") || section(body, "One owner question")

  @spec host_receipt_required?(String.t()) :: boolean()
  def host_receipt_required?(body), do: String.contains?(current_blocker(body) || "", "MachPortRendezvousServer")

  defp current_next_action(body) do
    field(body, "Next action") || field(body, "Required owner/operator action") || section(body, "Next action")
  end

  @spec decision_status(String.t()) :: String.t()
  def decision_status(body) when is_binary(body) do
    canonical = field(body, "Decision status")
    stage = current_stage(body) || ""

    cond do
      is_binary(canonical) ->
        case canonical |> String.trim() |> String.downcase() do
          "resolved" -> "resolved"
          "none" -> "none"
          _ -> "waiting_for_owner"
        end

      section(body, "One owner question") != nil ->
        "waiting_for_owner"

      Regex.match?(~r/\b(owner|human|operator)\b.*\b(decision|answer|approval|input)\b.*\b(required|pending|needed|waiting)\b/i, stage) ->
        "waiting_for_owner"

      true ->
        "none"
    end
  end

  @spec milestones([map()]) :: [map()]
  def milestones(issues) do
    issues
    |> Enum.filter(&(Map.get(&1, :milestone) != nil))
    |> Enum.group_by(& &1.milestone.id)
    |> Enum.map(fn {_id, items} ->
      included = Enum.reject(items, &excluded_from_progress?/1)
      Map.merge(hd(items).milestone, %{total: length(included), done: Enum.count(included, &completed?/1)})
    end)
    |> Enum.sort_by(&{&1.sort_order || 1.0e100, &1.name})
  end

  @spec progress([map()]) :: %{done: non_neg_integer(), total: non_neg_integer(), unassigned: non_neg_integer()}
  def progress(issues) do
    included = Enum.reject(issues, &excluded_from_progress?/1)

    %{
      done: Enum.count(included, &completed?/1),
      total: length(included),
      unassigned: Enum.count(included, &(Map.get(&1, :milestone) == nil))
    }
  end

  defp milestone(%{"id" => id, "name" => name} = value) when is_binary(id) and is_binary(name),
    do: %{id: id, name: name, target_date: value["targetDate"], sort_order: value["sortOrder"]}

  defp milestone(_value), do: nil

  defp dependencies(issue) do
    issue
    |> get_in(["inverseRelations", "nodes"])
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"type" => "blocks", "issue" => %{"id" => id, "identifier" => identifier} = dependency} ->
        [
          %{
            id: id,
            identifier: identifier,
            state: get_in(dependency, ["state", "name"]),
            state_type: get_in(dependency, ["state", "type"]),
            url: safe_linear_url(dependency["url"])
          }
        ]

      _ ->
        []
    end)
  end

  defp completed?(item), do: Map.get(item, :state_type) == "completed" or Map.get(item, :state) == "Done"

  defp excluded_from_progress?(item),
    do: Map.get(item, :state_type) == "canceled" or Map.get(item, :state) in ["Canceled", "Cancelled", "Duplicate"]

  @spec workspace_binding(map() | String.t() | nil, String.t()) :: map() | nil
  def workspace_binding(issue, workpad \\ "") do
    if Project.current(), do: registered_evidence(issue), else: legacy_binding(issue, workpad)
  end

  defp legacy_binding(issue, workpad) do
    {identifier, id} = if is_map(issue), do: {Map.get(issue, :identifier), Map.get(issue, :id)}, else: {issue, nil}

    with workspace when is_binary(workspace) <- legacy_workspace(identifier) do
      binding = %{
        "identifier" => identifier,
        "workspace" => workspace,
        "artifact_folder" => legacy_artifact_folder(workspace, workpad)
      }

      if OperatorScope.public_id?(id), do: Map.put(binding, "issue_id", id), else: binding
    end
  end

  defp registered_evidence(%{id: id}) when not is_binary(id) or id == "", do: nil

  defp registered_evidence(issue) do
    case Project.inspect_issue(issue) do
      {:ok, evidence} -> evidence
      {:error, _reason} -> nil
    end
  end

  @spec workspace_path(map() | String.t() | nil) :: Path.t() | nil
  def workspace_path(issue), do: workspace_binding(issue)["workspace"]

  defp legacy_workspace(identifier) when is_binary(identifier) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_-]*\z/, identifier) do
      root = Config.local_workspace_root()
      candidate = Path.join(root, identifier)

      with {:ok, canonical_root} <- PathSafety.canonicalize(root),
           {:ok, canonical} <- PathSafety.canonicalize(candidate),
           true <- canonical == Path.join(canonical_root, identifier),
           true <- File.dir?(Path.join(canonical, ".git")) do
        canonical
      else
        _ -> nil
      end
    end
  end

  defp legacy_workspace(_identifier), do: nil

  @spec artifact(map() | String.t(), String.t(), String.t()) :: {:ok, String.t()} | {:error, atom()}
  def artifact(issue, workpad, name) do
    folder = workspace_binding(issue, workpad)["artifact_folder"]

    with true <- name in artifact_names(folder),
         path = Path.join(folder, name),
         {:ok, ^path} <- PathSafety.canonicalize(path),
         {:ok, %{type: :regular, links: 1, size: size} = expected} when size <= 262_144 <- File.lstat(path),
         {:ok, result} <- File.open(path, [:read, :binary, :raw], &read_artifact(&1, expected)) do
      result
    else
      _ -> {:error, :artifact_unavailable}
    end
  end

  defp read_artifact(file, expected) do
    with {:ok, file_info} <- :file.read_file_info(file),
         %{type: :regular, links: 1} = actual <- File.Stat.from_record(file_info),
         true <- actual.inode == expected.inode and actual.major_device == expected.major_device do
      artifact_text(:file.read(file, 262_145))
    else
      _ -> {:error, :artifact_unavailable}
    end
  end

  defp artifact_text(:eof), do: {:ok, ""}

  defp artifact_text(result) do
    with {:ok, content} when byte_size(content) <= 262_144 <- result,
         true <- String.valid?(content) do
      {:ok, content}
    else
      _ -> {:error, :artifact_unavailable}
    end
  end

  @spec changes(map() | String.t()) :: String.t()
  def changes(issue) do
    with workspace when is_binary(workspace) <- workspace_path(issue),
         {output, 0} <-
           System.cmd("git", ["--no-optional-locks", "-C", workspace, "status", "--short", "--untracked-files=all"], stderr_to_stdout: true) do
      String.slice(output, 0, 32_000)
    else
      _ -> "Workspace changes are unavailable."
    end
  end

  @spec requeue_review(map(), String.t(), String.t(), (String.t(), map() -> term())) :: {:ok, map()} | {:error, term()}
  def requeue_review(item, held_at, note, query \\ &Client.graphql/2),
    do: mutation(__MODULE__, {:requeue_review, item, held_at, note, query})

  defp requeue_reviewed_work(%{id: id, identifier: identifier} = item, held_at, note, query, expected_scope)
       when is_binary(held_at) and is_binary(note) and byte_size(note) <= 8_000 do
    query_text = """
    query SymphonyReviewedIssue($id: String!) {
      issue(id: $id) {
        id identifier updatedAt project { slugId } state { name }
        comments(first: 50) { nodes { id body updatedAt } pageInfo { hasNextPage } }
      }
    }
    """

    with :ok <- guard_review_scope(expected_scope),
         project when is_map(project) <- Project.current(),
         %{operator: %{error: nil, holds: holds}, running: running} <- Orchestrator.snapshot(),
         false <- Enum.any?(running, &(&1.issue_id == id)),
         %{"reason" => reason} = hold <- holds[id],
         ^held_at <- review_token(hold),
         false <- item.comments_incomplete,
         {:ok, %{"data" => %{"issue" => %{"id" => ^id, "identifier" => ^identifier} = fresh}}} <- query.(query_text, %{"id" => id}),
         true <- fresh["updatedAt"] == item.revision and get_in(fresh, ["project", "slugId"]) == project["linear_project"],
         fresh_state = get_in(fresh, ["state", "name"]),
         true <- fresh_state == item.state and fresh_state in Config.settings!().tracker.active_states,
         ^project <- Project.current(),
         true <- review_workspace?(item, hold),
         true <- review_checkpoint_ready?(fresh, item),
         ^project <- Project.current() do
      params = %{
        "id" => id,
        "reason" => reason,
        "held_at" => held_at,
        "instruction" => String.trim(note),
        "resume_state" => fresh_state,
        "resume_revision" => fresh["updatedAt"]
      }

      params = if expected_scope, do: Map.put(params, "expected_scope", expected_scope), else: params

      case Orchestrator.operator_control(Orchestrator, :release, params) do
        {:ok, _state} = result ->
          Orchestrator.request_refresh()
          result

        error ->
          error
      end
    else
      _ -> {:error, :review_hold_changed}
    end
  end

  defp requeue_reviewed_work(_, _, _, _, _), do: {:error, :review_hold_changed}

  defp guard_review_scope(nil), do: :ok

  defp guard_review_scope(expected) do
    case OperatorScope.current() do
      {:ok, %{id: ^expected}} -> :ok
      _ -> {:error, :scope_unavailable}
    end
  end

  @spec review_token(map() | nil) :: String.t() | nil
  def review_token(%{"reason" => "awaiting_review", "held_at" => at}) when is_binary(at) and at != "", do: at
  def review_token(%{"reason" => "Stopped by operator", "stopped_at" => at}) when is_binary(at) and at != "", do: at
  def review_token(_hold), do: nil

  @spec review_workspace?(map(), map()) :: boolean()
  def review_workspace?(%{workspace: workspace} = item, _hold) when is_binary(workspace),
    do: workspace == workspace_path(item)

  def review_workspace?(%{state: "Todo", workspace: nil} = item, %{"reason" => "awaiting_review", "recovered" => true}),
    do: Project.unprepared_for_recovery?(item)

  def review_workspace?(%{state: "Todo", workspace: nil} = item, %{"reason" => "Stopped by operator"}),
    do: Project.unprepared_for_recovery?(item)

  def review_workspace?(_item, _hold), do: false

  defp review_checkpoint_ready?(%{"comments" => %{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => false}}} = fresh, item)
       when is_list(nodes) do
    workpad = latest_workpad(fresh)
    body = workpad["body"] || ""

    body == item.workpad and workpad["id"] == item.workpad_id and workpad["updatedAt"] == item.workpad_updated_at and
      current_host_check?(%{item | host_receipt_required: host_receipt_required?(body)})
  end

  defp review_checkpoint_ready?(_fresh, _item), do: false

  defp current_host_check?(item), do: not item.host_receipt_required or match?(%{"status" => "passed"}, OperatorVerification.bound_receipt(item))

  @type admission :: {:api | :interactive, String.t() | nil}

  @spec resume(map(), String.t(), (String.t(), map() -> term()) | nil) :: :ok | {:error, term()}
  def resume(item, note, query \\ nil), do: mutation(__MODULE__, {:resume, item, note, query})

  @spec resume_target(String.t(), String.t(), String.t(), admission()) :: :ok | {:error, term()}
  def resume_target(id, revision, note, admission \\ {:interactive, nil}),
    do: mutation(__MODULE__, {:resume_target, id, revision, note, admission})

  defp resume_checkpoint(item, note, unbound_query, {channel, expected_scope}) do
    with true <- is_binary(note) and byte_size(String.trim(note)) in 1..8_000,
         true <- item.workpad != "" and not item.comments_incomplete,
         {:ok, scope, tracker} <- capture_checkpoint_scope(expected_scope),
         {:ok, hold} <- paused_checkpoint(item),
         :ok <- initialize_resume_hold(channel, scope, hold),
         {:ok, lease} <- Orchestrator.decision_reservation(Orchestrator, :acquire, item.id) do
      try do
        query = checkpoint_query(unbound_query, tracker)
        return_to_todo(item, String.trim(note), query, scope, hold, lease)
      after
        Orchestrator.decision_reservation(Orchestrator, :release, item.id, lease)
      end
    else
      {:error, code} when code in [:legacy_hold_requires_review, :scope_unavailable] -> {:error, code}
      _ -> {:error, :resume_rejected_refresh_and_check_scope}
    end
  end

  defp initialize_resume_hold(:api, %{kind: :raw, id: expected}, %{"reason" => "Stopped by operator"} = hold) do
    if hold["scope"] == expected, do: :ok, else: {:error, :legacy_hold_requires_review}
  end

  defp initialize_resume_hold(_channel, _scope, _hold), do: :ok

  defp capture_checkpoint_scope(expected) do
    case OperatorScope.capture() do
      {:ok, %{id: id}, _} = binding when is_nil(expected) or id == expected -> binding
      _ -> {:error, :scope_unavailable}
    end
  end

  defp checkpoint_query(nil, tracker) do
    fn query, variables ->
      Client.graphql(query, variables,
        tracker_settings: tracker,
        request_fun: fn payload, headers ->
          case Req.post(tracker.endpoint, json: payload, headers: headers, retry: false, redirect: false, receive_timeout: 15_000) do
            {:ok, %{status: 200} = result} -> {:ok, result}
            _ -> {:error, :checkpoint_unavailable}
          end
        end
      )
    end
  end

  defp checkpoint_query(query, _tracker), do: query

  defp return_to_todo(item, note, query, scope, hold, lease) do
    with {:ok, issue} <- read_checkpoint(item.id, query),
         true <- same_checkpoint?(issue, item, scope.tracker_project) and get_in(issue, ["state", "type"]) in ["backlog", "started", "unstarted"],
         :ok <- legacy_blocker(item, issue),
         :ok <- ready_dependencies(issue),
         {:ok, ^scope} <- OperatorScope.current(),
         true <- is_binary(item.workspace) and item.workspace == workspace_path(item),
         :ok <- require_host_check(item),
         {:ok, ^hold} <- paused_checkpoint(item),
         :ok <- Orchestrator.decision_reservation(Orchestrator, :validate, item.id, lease),
         %{"id" => target} when is_binary(target) <- todo_state(issue) do
      write_todo(item, target, note, query, scope, hold, lease)
    else
      {:error, code} when code in [:dependencies_unresolved, :host_verification_required, :owner_request_open] ->
        {:error, code}

      _ ->
        {:error, :resume_rejected_refresh_and_check_scope}
    end
  end

  defp todo_state(issue) do
    issue |> get_in(["team", "states", "nodes"]) |> List.wrap() |> Enum.find(&(&1["name"] == "Todo"))
  end

  defp write_todo(item, target, note, query, scope, hold, lease) do
    # Only the independent tracker read can confirm a successful or interrupted mutation.
    query.(
      "mutation SymphonyOperatorResume($id: String!, $state: String!) { issueUpdate(id: $id, input: {stateId: $state}) { success } }",
      %{"id" => item.id, "state" => target}
    )

    with {:ok, ^scope} <- OperatorScope.current(),
         {:ok, issue} <- read_checkpoint(item.id, query),
         %{"id" => ^target, "name" => "Todo"} <- issue["state"],
         true <- same_workpad?(issue, item, scope.tracker_project),
         :ok <- ready_dependencies(issue),
         {:ok, _} <-
           Orchestrator.operator_control(Orchestrator, :legacy_resume_confirmed, %{
             "id" => item.id,
             "note" => note,
             "hold" => hold,
             "lease" => lease,
             "expected_scope" => scope.id
           }) do
      refresh()
      Orchestrator.request_refresh()
      :ok
    else
      _ -> {:error, :resume_unconfirmed}
    end
  end

  defp paused_checkpoint(item) do
    case Orchestrator.snapshot() do
      %{running: [], operator: %{paused: true, error: nil, holds: holds}} ->
        hold = holds[item.id]

        if (item.attention or not is_nil(hold)) and (is_nil(hold) or raw_stop_hold?(hold)) do
          {:ok, hold}
        end

      _ ->
        nil
    end
  end

  defp raw_stop_hold?(%{"reason" => "Stopped by operator"}), do: is_nil(Project.current())
  defp raw_stop_hold?(_hold), do: false

  defp legacy_blocker(item, issue) do
    case {item.decision, OperatorDecision.parse(latest_workpad(issue)["body"] || "")} do
      {nil, :none} -> :ok
      _ -> {:error, :owner_request_open}
    end
  end

  defp require_host_check(item) do
    if current_host_check?(item), do: :ok, else: {:error, :host_verification_required}
  end

  defp ready_dependencies(%{"inverseRelations" => %{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => false}}} = issue)
       when is_list(nodes) do
    terminal = Config.settings!().tracker.terminal_states

    if Enum.all?(dependencies(issue), &(&1.state in terminal)) do
      :ok
    else
      {:error, :dependencies_unresolved}
    end
  end

  defp ready_dependencies(_issue), do: {:error, :dependencies_unresolved}

  defp read_checkpoint(id, query) do
    case query.(@checkpoint_query, %{"id" => id}) do
      {:ok, %{"data" => %{"issue" => issue}}} when is_map(issue) -> {:ok, issue}
      _ -> {:error, :checkpoint_unavailable}
    end
  end

  defp same_checkpoint?(issue, item, project), do: issue["updatedAt"] == item.revision and same_workpad?(issue, item, project)

  defp same_workpad?(issue, item, project) do
    workpad = latest_workpad(issue)

    issue["id"] == item.id and issue["identifier"] == item.identifier and
      get_in(issue, ["project", "slugId"]) == project and
      get_in(issue, ["comments", "pageInfo", "hasNextPage"]) == false and
      workpad["id"] == item.workpad_id and workpad["updatedAt"] == item.workpad_updated_at and
      (workpad["body"] || "") == item.workpad
  end

  defp incomplete_comments?(issue), do: get_in(issue, ["comments", "pageInfo", "hasNextPage"]) == true

  @doc false
  @spec board_workpad(map()) :: String.t()
  def board_workpad(issue), do: latest_workpad(issue)["body"] || ""

  defp latest_workpad(issue) do
    get_in(issue, ["comments", "nodes"])
    |> List.wrap()
    |> Enum.filter(&String.starts_with?(&1["body"] || "", "## Symphony Workpad"))
    |> Enum.max_by(&(&1["updatedAt"] || ""), fn -> %{} end)
  end

  defp field(body, label) do
    case Regex.run(~r/(?:^|\n)-?[ \t]*#{Regex.escape(label)}:[ \t]*([^\n]+)/i, body) do
      [_, value] -> String.trim(value)
      _ -> nil
    end
  end

  defp heading_value(body, label) do
    case Regex.run(~r/(?:^|\n)###\s+#{Regex.escape(label)}:\s*([^\n]+)/i, body) do
      [_, value] -> String.trim(value)
      _ -> nil
    end
  end

  defp section(body, title) do
    case String.split(body, "### " <> title, parts: 2) do
      [_, rest] -> rest |> String.split("\n### ", parts: 2) |> hd() |> String.trim()
      _ -> nil
    end
  end

  defp artifact_names(folder) when is_binary(folder) do
    case File.ls(folder) do
      {:ok, names} ->
        names
        |> Enum.filter(fn name ->
          Path.extname(name) in [".md", ".json"] and match?({:ok, %{type: :regular, links: 1}}, File.lstat(Path.join(folder, name)))
        end)
        |> Enum.sort()
        |> Enum.take(100)

      _ ->
        []
    end
  end

  defp artifact_names(_folder), do: []

  defp legacy_artifact_folder(workspace, body) do
    with raw when is_binary(raw) <- field(body, "Registered artifact folder"),
         folder <- String.trim_trailing(String.trim(raw, "`"), "."),
         {:ok, canonical} <- PathSafety.canonicalize(folder),
         true <- String.starts_with?(canonical, Path.join(workspace, ".ai/work") <> "/") do
      canonical
    else
      _ -> nil
    end
  end

  defp safe_linear_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: "linear.app"} -> url
      _ -> nil
    end
  end

  defp safe_linear_url(_url), do: nil

  defp include_runtime_blockers(issues, scope_id) do
    case Orchestrator.scoped_snapshot(Orchestrator, 15_000, scope_id) do
      %{blocked: blocked} ->
        blocked = Map.new(blocked, &{&1.issue_id, &1})
        Enum.map(issues, &merge_runtime_blocker(&1, blocked))

      _ ->
        issues
    end
  end

  defp merge_runtime_blocker(item, blocked) do
    case Map.get(blocked, item.id) do
      nil ->
        item

      entry ->
        %{
          item
          | attention: true,
            stage: item.stage || "Waiting for operator input",
            blocker: item.blocker || entry.error
        }
    end
  end
end
