defmodule SymphonyElixir.WorkflowReporting do
  @moduledoc """
  Validates a workflow definition and projects observations from its bound coordinator.
  """

  alias SymphonyElixir.RunHistory

  @explained_outcomes ~w(failed interrupted blocked)
  @outcomes ~w(completed skipped) ++ @explained_outcomes
  @occurrence_fields ~w(id stage_id entered_at finished_at outcome)a
  @stage_detail_fields ~w(reason next_action)a
  @stage_detail_keys Map.new(@stage_detail_fields, &{Atom.to_string(&1), &1})
  @saved_fields ~w(version stages roles coordinator_id current_occurrence_id occurrences agents waits)
  @stage_detail_bytes 240
  @unsafe_stage_detail ~r"""
  [\p{Cc}\p{Zl}\p{Zp}]
  | [a-z][a-z\d+.-]*://
  | (?:^|\W)//(?=[a-z\d])
  | www\.
  | (?:data|javascript|mailto|tel):(?=\S)
  """iux
  @agent_states ~w(pending working waiting idle completed failed interrupted)
  @terminal_agent_states ~w(completed failed interrupted)
  # Codex emits `interacted` for both queued messages and follow-up turns.
  @activity_statuses %{"started" => "working", "interacted" => nil, "interrupted" => "interrupted", "completed" => "completed"}
  @id_pattern ~r/\A[a-z0-9][a-z0-9-]{0,47}\z/
  @max_entries 128
  @max_agents 64
  @max_turns_per_agent 128

  @spec id() :: String.t()
  def id, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  @spec protocol_id?(term()) :: boolean()
  def protocol_id?(id), do: is_binary(id) and Regex.match?(~r/\A[A-Za-z0-9_-]{1,128}\z/, id)

  @spec max_stage_detail_bytes() :: pos_integer()
  def max_stage_detail_bytes, do: @stage_detail_bytes

  @spec definition(term()) :: {:ok, map()} | :error
  def definition(%{"version" => 1, "stages" => stages, "roles" => roles} = raw) when map_size(raw) == 3 do
    with {:ok, roles} <- definition_entries(roles, ~w(id label group color description output)a),
         {:ok, stages} <- definition_entries(stages, ~w(id label team)a),
         true <- Enum.all?(stages, &valid_team?(&1.team, roles)) do
      {:ok, %{version: 1, stages: stages, roles: roles}}
    else
      _ -> :error
    end
  end

  def definition(_), do: :error

  @spec new(map() | nil, String.t()) :: map()
  def new(definition, root_id) do
    %{
      definition: definition,
      root_id: root_id,
      current_occurrence_id: nil,
      occurrences: [],
      agents: %{},
      agent_turns: %{},
      waits: [],
      candidates: %{},
      recent_activity: []
    }
  end

  # RuntimeStream retires outstanding lookup IDs with the previous turn.
  @spec begin_turn(map()) :: map()
  def begin_turn(state), do: %{state | candidates: %{}}

  @spec public(map() | nil) :: map() | nil
  def public(%{definition: %{} = definition} = state), do: public_view(state, definition)

  def public(%{definition: nil, root_id: root} = state) when is_binary(root) do
    public_view(state, %{version: nil, stages: [], roles: []})
  end

  def public(_), do: nil

  defp public_view(state, definition) do
    Map.merge(definition, %{
      coordinator_id: state.root_id,
      current_occurrence_id: state.current_occurrence_id,
      occurrences: Enum.reverse(state.occurrences),
      agents: state.agents |> Map.values() |> Enum.sort_by(& &1.id),
      waits: Enum.reverse(state.waits)
    })
  end

  @spec restore(term()) :: {:ok, map() | nil} | :error
  def restore(nil), do: {:ok, nil}

  def restore(%{"version" => nil, "stages" => [], "roles" => [], "waits" => [], "occurrences" => [], "current_occurrence_id" => nil} = saved) do
    with true <- valid_saved_fields?(saved),
         {:ok, agents} <- read_public_entries(saved["agents"], ~w(id parent_id role status)a, &valid_agent?/1),
         true <- protocol_id?(saved["coordinator_id"]) do
      view = %{
        version: nil,
        stages: [],
        roles: [],
        waits: [],
        occurrences: [],
        current_occurrence_id: nil,
        agents: agents,
        coordinator_id: saved["coordinator_id"]
      }

      {:ok, view}
    else
      _ -> :error
    end
  end

  def restore(%{} = saved) do
    entries = saved["occurrences"]

    with true <- valid_saved_fields?(saved),
         {:ok, definition} <- definition(Map.take(saved, ~w(version stages roles))),
         validate = &valid_occurrence?(&1, definition),
         {:ok, occurrences} <- read_public_entries(entries, @occurrence_fields, validate, @stage_detail_fields),
         {:ok, agents} <- read_public_entries(saved["agents"], ~w(id parent_id role status)a, &valid_agent?/1),
         {:ok, waits} <- read_public_entries(saved["waits"], ~w(id revision occurrence_id requester_id responder_id question status)a, &valid_wait?/1),
         coordinator = saved["coordinator_id"],
         true <- is_nil(coordinator) or protocol_id?(coordinator),
         current = saved["current_occurrence_id"],
         true <- is_nil(current) or Enum.any?(occurrences, &(&1.id == current and is_nil(&1.outcome))) do
      {:ok, Map.merge(definition, %{coordinator_id: coordinator, current_occurrence_id: current, occurrences: occurrences, agents: agents, waits: waits})}
    else
      _ -> :error
    end
  end

  def restore(_), do: :error

  @spec report(map() | nil, map(), String.t()) :: {:ok, map(), map(), nil | {String.t(), String.t()}} | {:error, atom()}
  def report(%{definition: %{stages: stages}, current_occurrence_id: nil} = state, %{"type" => "stage_enter", "stage" => stage_id} = args, at)
      when map_size(args) == 2 do
    with %{label: label} <- Enum.find(stages, &(&1.id == stage_id)),
         true <- length(state.occurrences) < @max_entries do
      entry = %{id: id(), stage_id: stage_id, entered_at: at, finished_at: nil, outcome: nil}
      next = %{state | current_occurrence_id: entry.id, occurrences: [entry | state.occurrences]}
      {:ok, next, %{"occurrence_id" => entry.id}, {"Stage entered", label}}
    else
      _ -> {:error, :unknown_stage_or_report_limit}
    end
  end

  def report(%{current_occurrence_id: current}, %{"type" => "stage_enter"}, _at) when is_binary(current),
    do: {:error, :stage_already_open}

  def report(%{definition: %{}} = state, %{"type" => "stage_finish", "occurrence_id" => id, "outcome" => outcome} = args, at)
      when outcome in @outcomes do
    with {:ok, details} <- report_stage_details(args, outcome) do
      finish_stage(state, id, outcome, details, at)
    end
  end

  def report(
        %{definition: %{}, current_occurrence_id: id} = state,
        %{"type" => "wait_open", "occurrence_id" => id, "requester_id" => from, "responder_id" => to, "question" => question} = args,
        _at
      )
      when map_size(args) == 5 and is_binary(id) do
    from = thread_id(state, from)
    to = thread_id(state, to)

    if from != to and known_thread?(state, from) and known_thread?(state, to) and safe_text?(question, 4_000) and length(state.waits) < @max_entries do
      wait = %{
        id: id(),
        revision: id(),
        occurrence_id: id,
        requester_id: from,
        responder_id: to,
        question: question,
        status: "open"
      }

      {:ok, %{state | waits: [wait | state.waits]}, %{"request_id" => wait.id, "revision" => wait.revision}, {"Agent wait opened", ""}}
    else
      {:error, :invalid_wait}
    end
  end

  def report(
        %{definition: %{}} = state,
        %{"type" => "wait_close", "occurrence_id" => occurrence, "request_id" => id, "revision" => revision, "outcome" => outcome} = args,
        _at
      )
      when map_size(args) == 5 and outcome in ["resolved", "canceled"] do
    case Enum.find(state.waits, &(&1.id == id)) do
      %{occurrence_id: ^occurrence, revision: ^revision, status: "open"} ->
        waits = Enum.map(state.waits, &finish_wait(&1, id, outcome))
        {:ok, %{state | waits: waits}, %{"request_id" => id, "outcome" => outcome}, {"Agent wait #{outcome}", ""}}

      %{occurrence_id: ^occurrence, revision: ^revision, status: ^outcome} ->
        {:ok, state, %{"request_id" => id, "outcome" => outcome}, nil}

      _ ->
        {:error, :stale_wait}
    end
  end

  def report(_state, _args, _at), do: {:error, :invalid_report}

  defp finish_stage(state, id, outcome, details, at) do
    result = %{"occurrence_id" => id, "outcome" => outcome}

    case Enum.find(state.occurrences, &(&1.id == id)) do
      %{outcome: ^outcome} = previous ->
        if Map.take(previous, @stage_detail_fields) == details, do: {:ok, state, result, nil}, else: {:error, :stale_occurrence}

      %{outcome: nil} when id == state.current_occurrence_id and outcome == "failed" and not is_map_key(details, :reason) ->
        {:error, :invalid_report}

      %{id: ^id, outcome: nil, stage_id: stage_id} when id == state.current_occurrence_id ->
        occurrences = Enum.map(state.occurrences, &finish_occurrence(&1, id, outcome, at, details))
        label = Enum.find(state.definition.stages, &(&1.id == stage_id)).label
        text = Enum.join([label | List.wrap(details[:reason])], " · ")
        {:ok, %{state | current_occurrence_id: nil, occurrences: occurrences}, result, {"Stage #{outcome}", text}}

      _ ->
        {:error, :stale_occurrence}
    end
  end

  @spec notification(map(), map(), String.t()) :: {map(), [String.t()]}
  def notification(state, %{"method" => "thread/started", "params" => %{"thread" => thread}}, _turn),
    do: {bind_agent(state, thread, nil), []}

  def notification(state, %{"method" => "thread/status/changed", "params" => %{"threadId" => id, "status" => status}}, _turn),
    do: {update_agent(state, id, thread_status(status)), []}

  def notification(state, %{"method" => "turn/started", "params" => %{"threadId" => id, "turn" => %{"id" => turn, "status" => "inProgress"}}}, _turn) do
    turns = agent_turns(state, id)

    if is_map_key(state.agents, id) and is_nil(turns.active_id) and new_turn_id?(turns, turn) do
      # Reserve the active ID now so its eventual completion can always close it.
      turns = %{turns | active_id: turn, seen: MapSet.put(turns.seen, turn)}

      state =
        state
        |> put_in([:agent_turns, id], turns)
        |> put_in([:agents, id, :status], "working")

      {state, []}
    else
      {state, []}
    end
  end

  def notification(state, %{"method" => "turn/completed", "params" => %{"threadId" => id, "turn" => %{"id" => turn, "status" => status}}}, _turn)
      when status in @terminal_agent_states and is_binary(turn) do
    turns = agent_turns(state, id)

    cond do
      turns.active_id == turn ->
        state = state |> put_in([:agent_turns, id, :active_id], nil) |> put_in([:agents, id, :status], status)
        {state, []}

      is_map_key(state.agents, id) and new_turn_id?(turns, turn) ->
        {put_in(state, [:agent_turns, id], %{turns | seen: MapSet.put(turns.seen, turn)}), []}

      true ->
        {state, []}
    end
  end

  def notification(state, %{"method" => "item/completed", "params" => %{"threadId" => thread, "turnId" => turn, "item" => item}}, active_turn) do
    if known_thread?(state, thread) and protocol_id?(turn) and (thread != state.root_id or turn == active_turn) do
      agent_item(state, thread, turn, item)
    else
      {state, []}
    end
  end

  def notification(state, _notification, _turn), do: {state, []}

  @spec lookup_result(map(), String.t(), map() | nil) :: map()
  def lookup_result(state, id, result) do
    candidate = state.candidates[id]
    state = if candidate && match?(%{"id" => ^id}, result), do: bind_agent(state, result, candidate), else: state
    %{state | candidates: Map.delete(state.candidates, id)}
  end

  @spec known_thread?(map() | nil, term()) :: boolean()
  def known_thread?(%{root_id: root, agents: agents}, id) when is_binary(id), do: root == id or Map.has_key?(agents, id)
  def known_thread?(_state, _id), do: false

  defp agent_turns(state, id), do: Map.get(state.agent_turns, id, %{active_id: nil, seen: MapSet.new()})

  defp new_turn_id?(turns, turn), do: protocol_id?(turn) and MapSet.size(turns.seen) < @max_turns_per_agent and not MapSet.member?(turns.seen, turn)

  defp agent_item(state, thread, _turn, %{"type" => "collabAgentToolCall", "senderThreadId" => thread} = item) do
    states = if is_map(item["agentsStates"]), do: item["agentsStates"], else: %{}

    state =
      Enum.reduce(states, state, fn {id, status}, acc ->
        case acc.candidates[id] do
          %{parent_id: parent} when parent != thread -> acc
          _ -> update_agent(acc, id, collab_status(status))
        end
      end)

    if item["tool"] == "spawnAgent" and item["status"] == "completed" and is_list(item["receiverThreadIds"]) do
      ids =
        item["receiverThreadIds"]
        |> Enum.take(8)
        |> Enum.filter(&new_candidate?(state, &1))
        |> Enum.uniq()
        |> Enum.take(candidate_slots(state))

      candidates = Map.new(ids, &{&1, %{parent_id: thread, status: collab_status(states[&1]), source: :spawn}})
      {%{state | candidates: Map.merge(state.candidates, candidates)}, ids}
    else
      {state, []}
    end
  end

  defp agent_item(state, thread, turn, %{"type" => "subAgentActivity", "id" => item_id, "agentThreadId" => id, "kind" => kind})
       when is_map_key(@activity_statuses, kind) do
    key = {thread, turn, item_id}

    if protocol_id?(item_id) and key not in state.recent_activity do
      observe_activity(state, thread, id, @activity_statuses[kind], key)
    else
      {state, []}
    end
  end

  defp agent_item(state, _thread, _turn, _item), do: {state, []}

  defp observe_activity(state, parent, id, status, key) do
    case state.agents[id] || state.candidates[id] do
      %{parent_id: ^parent} ->
        {state |> update_agent(id, status) |> remember_activity(key), []}

      nil ->
        if new_candidate?(state, id) and candidate_slots(state) > 0 do
          candidate = %{parent_id: parent, status: status, source: :activity}
          {state |> put_in([:candidates, id], candidate) |> remember_activity(key), [id]}
        else
          {state, []}
        end

      _ ->
        {state, []}
    end
  end

  defp new_candidate?(state, id), do: protocol_id?(id) and !known_thread?(state, id) and !is_map_key(state.candidates, id)

  defp candidate_slots(state), do: max(0, @max_agents - map_size(state.agents) - map_size(state.candidates))

  defp remember_activity(state, key), do: %{state | recent_activity: Enum.take([key | state.recent_activity], @max_entries)}

  defp bind_agent(state, %{"id" => id} = thread, expected) do
    spawned = source_metadata(thread["source"])
    parent = parent_thread(thread["parentThreadId"], spawned["parent_thread_id"], expected)

    if authorizable_agent?(state, id, parent, expected && expected.parent_id) do
      observed =
        case state.candidates[id] do
          %{parent_id: ^parent, status: status} -> status
          _ -> nil
        end

      metadata_status = thread_status(thread["status"])
      status = Enum.find([observed, metadata_status], &(&1 in @terminal_agent_states)) || observed || metadata_status
      role = role_id(state.definition, thread["agentRole"] || spawned["agent_role"])
      agent = %{id: id, parent_id: parent, role: role, status: status}
      %{state | agents: Map.put(state.agents, id, agent), candidates: Map.delete(state.candidates, id)}
    else
      state
    end
  end

  defp bind_agent(state, _thread, _expected), do: state

  defp parent_thread(nil, nil, %{source: :spawn, parent_id: parent}), do: parent
  defp parent_thread(nil, parent, _expected), do: parent
  defp parent_thread(parent, nil, _expected), do: parent
  defp parent_thread(parent, parent, _expected), do: parent
  defp parent_thread(_current, _source, _expected), do: nil

  defp source_metadata(%{"subAgent" => %{"thread_spawn" => details}}) when is_map(details), do: details
  defp source_metadata(_source), do: %{}

  defp authorizable_agent?(state, id, parent, expected) do
    protocol_id?(id) and !known_thread?(state, id) and known_thread?(state, parent) and
      (is_nil(expected) or expected == parent) and map_size(state.agents) < @max_agents
  end

  defp role_id(%{roles: roles}, role) when is_binary(role), do: Enum.find_value(roles, &if(&1.id == role, do: role))
  defp role_id(_definition, _role), do: nil

  defp update_agent(state, id, status) when is_binary(status) do
    collection = if is_map_key(state.agents, id), do: :agents, else: :candidates
    # A tracked turn stays open until its own terminal frame arrives.
    active_turn = get_in(state, [:agent_turns, id, :active_id])
    awaiting_terminal? = is_binary(active_turn) and status in ["idle" | @terminal_agent_states]

    case {state[collection][id], awaiting_terminal?} do
      {%{status: previous}, false} when previous not in @terminal_agent_states and previous != status ->
        put_in(state, [collection, id, :status], status)

      _ ->
        state
    end
  end

  defp update_agent(state, _id, _status), do: state

  defp collab_status(%{"status" => status}) do
    %{"pendingInit" => "pending", "running" => "working", "interrupted" => "interrupted", "completed" => "completed", "errored" => "failed", "shutdown" => "interrupted"}[status]
  end

  defp collab_status(_), do: nil

  defp thread_status(%{"type" => "active", "activeFlags" => flags}) when is_list(flags) do
    if Enum.any?(flags, &(&1 in ["waitingOnApproval", "waitingOnUserInput"])), do: "waiting", else: "working"
  end

  defp thread_status(%{"type" => "idle"}), do: "idle"
  defp thread_status(%{"type" => "systemError"}), do: "failed"
  defp thread_status(_), do: nil

  defp definition_entries(values, keys) when is_list(values) and length(values) in 1..32 do
    read_public_entries(values, keys, fn entry ->
      Regex.match?(@id_pattern, if(is_binary(entry.id), do: entry.id, else: "")) and
        Enum.all?(keys -- [:id, :team], &safe_text?(entry[&1], 256))
    end)
    |> case do
      {:ok, entries} -> if unique_ids?(entries), do: {:ok, entries}, else: :error
      :error -> :error
    end
  end

  defp definition_entries(_values, _keys), do: :error

  defp valid_team?(team, roles) when is_list(team) and team != [],
    do: Enum.uniq(team) == team and Enum.all?(team, fn member -> Enum.any?(roles, &(&1.id == member)) end)

  defp valid_team?(_team, _roles), do: false

  defp unique_ids?(entries), do: length(Enum.uniq_by(entries, & &1.id)) == length(entries)

  defp valid_saved_fields?(saved), do: map_size(saved) == map_size(Map.take(saved, @saved_fields))

  defp read_public_entries(values, keys, validator, optional \\ [])

  defp read_public_entries(values, keys, validator, optional) when is_list(values) and length(values) <= @max_entries do
    result = Enum.map(values, &public_entry(&1, keys, optional))
    if Enum.all?(result, &(is_map(&1) and validator.(&1))), do: {:ok, result}, else: :error
  end

  defp read_public_entries(_values, _keys, _validator, _optional), do: :error

  defp public_entry(value, keys, optional) when is_map(value) do
    entry =
      for key <- keys ++ optional, field = Atom.to_string(key), Map.has_key?(value, field), into: %{} do
        {key, value[field]}
      end

    if map_size(value) == map_size(entry) and Enum.all?(keys, &Map.has_key?(entry, &1)), do: entry
  end

  defp public_entry(_value, _keys, _optional), do: nil

  defp valid_occurrence?(occurrence, definition) do
    protocol_id?(occurrence.id) and Enum.any?(definition.stages, &(&1.id == occurrence.stage_id)) and
      safe_text?(occurrence.entered_at, 32) and
      ((is_nil(occurrence.outcome) and is_nil(occurrence.finished_at)) or
         (occurrence.outcome in @outcomes and safe_text?(occurrence.finished_at, 32))) and
      valid_saved_stage_details?(occurrence)
  end

  defp valid_saved_stage_details?(occurrence) do
    details = Map.take(occurrence, @stage_detail_fields)

    allowed_stage_details?(details, occurrence.outcome) and
      Enum.all?(Map.values(details), &(is_binary(&1) and stage_detail_text(&1) == &1))
  end

  defp report_stage_details(args, outcome) do
    details =
      for {field, key} <- @stage_detail_keys, Map.has_key?(args, field), into: %{} do
        {key, stage_detail_text(args[field])}
      end

    if map_size(args) == 3 + map_size(details) and allowed_stage_details?(details, outcome) and Enum.all?(Map.values(details), &is_binary/1) do
      {:ok, details}
    else
      {:error, :invalid_report}
    end
  end

  defp allowed_stage_details?(details, outcome) do
    (map_size(details) == 0 or outcome in @explained_outcomes) and (outcome != "blocked" or Map.has_key?(details, :reason))
  end

  defp stage_detail_text(value) do
    with true <- safe_text?(value, @stage_detail_bytes),
         false <- Regex.match?(@unsafe_stage_detail, value),
         sanitized = value |> String.trim() |> RunHistory.safe_text(),
         true <- safe_text?(sanitized, @stage_detail_bytes) do
      sanitized
    else
      _ -> nil
    end
  end

  defp valid_agent?(agent) do
    protocol_id?(agent.id) and protocol_id?(agent.parent_id) and
      (is_nil(agent.role) or safe_text?(agent.role, 48)) and agent.status in [nil | @agent_states]
  end

  defp valid_wait?(wait) do
    Enum.all?([wait.id, wait.revision, wait.occurrence_id, wait.requester_id, wait.responder_id], &protocol_id?/1) and
      safe_text?(wait.question, 4_000) and wait.status in ~w(open resolved canceled)
  end

  defp safe_text?(text, max) do
    is_binary(text) and byte_size(text) in 1..max and String.valid?(text) and String.trim(text) != "" and
      not Regex.match?(~r/[\x00-\x1f\x7f]/u, text)
  end

  defp finish_occurrence(%{id: id} = occurrence, id, outcome, at, details) do
    Map.merge(%{occurrence | outcome: outcome, finished_at: at}, details)
  end

  defp finish_occurrence(occurrence, _id, _outcome, _at, _details), do: occurrence

  defp finish_wait(%{id: id} = wait, id, status), do: %{wait | status: status}
  defp finish_wait(wait, _id, _status), do: wait

  defp thread_id(state, "root"), do: state.root_id
  defp thread_id(_state, id), do: id
end
