defmodule SymphonyElixir.OperatorState do
  @moduledoc """
  Private, durable operator decisions for one workspace root.
  """

  alias SymphonyElixir.{Config, OperatorDecision, OperatorRequest, OperatorScope}

  @max_bytes 2_097_152
  @history_count 64
  @history_bytes 524_288
  @reserve_bytes 65_536
  @default %{paused: false, holds: %{}, instructions: %{}}

  @spec default() :: map()
  def default, do: @default

  @spec path() :: Path.t() | nil
  def path do
    if is_integer(Config.server_port()) do
      Path.join([Config.local_workspace_root(), ".symphony", "operator-state.json"])
    end
  end

  @spec load(Path.t() | nil) :: {:ok, map()} | {:error, atom()}
  def load(nil), do: {:ok, @default}

  def load(path) do
    with {:ok, %{type: :regular, size: size, mode: mode}} when size <= @max_bytes <- File.lstat(path),
         0 <- Bitwise.band(mode, 0o077),
         {:ok, content} <- File.read(path),
         {:ok, %{"paused" => paused, "holds" => holds, "instructions" => instructions} = state} <- Jason.decode(content),
         true <- is_boolean(paused) and is_map(holds) and is_map(instructions),
         true <- valid_instructions?(instructions),
         true <-
           Enum.all?(holds, fn {id, hold} ->
             is_binary(id) and is_map(hold) and is_binary(hold["identifier"]) and is_binary(hold["reason"])
           end),
         requests = Map.get(state, "owner_requests", %{}),
         operations = Map.get(state, "decision_operations", %{}),
         raw_controls = Map.get(state, "raw_controls", %{}),
         true <- valid_raw_controls?(raw_controls),
         true <- OperatorRequest.valid_store?(requests, holds),
         true <- OperatorDecision.valid_store?(operations, holds) do
      state = %{paused: paused, holds: holds, instructions: instructions}

      {:ok,
       state
       |> put_present(:owner_requests, requests)
       |> put_present(:decision_operations, operations)
       |> put_present(:raw_controls, raw_controls)}
    else
      {:error, :enoent} -> {:ok, @default}
      _ -> {:error, :invalid_operator_state}
    end
  end

  defp put_present(state, _key, values) when map_size(values) == 0, do: state
  defp put_present(state, key, values), do: Map.put(state, key, values)

  @spec holds(map(), String.t() | nil) :: map()
  def holds(operator, scope), do: Map.merge(scoped_controls(operator, scope, "holds"), operator.holds)

  @spec hold(map(), String.t() | nil, String.t()) :: map() | nil
  def hold(operator, scope, issue_id), do: operator.holds[issue_id] || scoped_controls(operator, scope, "holds")[issue_id]

  @spec instructions(map(), String.t() | :legacy | nil) :: map()
  def instructions(operator, :legacy), do: operator.instructions
  def instructions(operator, scope), do: scoped_controls(operator, scope, "instructions")

  @spec paused?(map(), String.t() | nil) :: boolean()
  def paused?(%{raw_controls: controls}, nil) when map_size(controls) > 0, do: true
  def paused?(operator, scope), do: Map.get(get_in(operator, [:raw_controls, scope]) || %{}, "paused", operator.paused)

  @spec pause(map(), String.t() | nil, boolean()) :: map()
  def pause(operator, nil, paused), do: %{operator | paused: paused}
  def pause(operator, scope, paused), do: update_scope(operator, scope, &Map.put(&1, "paused", paused))

  @spec stop(map(), String.t() | nil, String.t(), map()) :: map()
  def stop(operator, nil, issue_id, hold), do: put_in(operator.holds[issue_id], hold)

  def stop(operator, scope, issue_id, hold) do
    update_scoped_controls(operator, scope, "holds", &Map.put(&1, issue_id, Map.put(hold, "scope", scope)))
  end

  @spec instruct(map(), String.t() | nil, String.t(), String.t()) :: map()
  def instruct(operator, nil, issue_id, note), do: put_in(operator.instructions[issue_id], note)

  def instruct(operator, scope, issue_id, note) do
    update_scoped_controls(operator, scope, "instructions", &Map.put(&1, issue_id, note))
  end

  @spec release(map(), String.t() | nil, String.t()) :: map()
  def release(operator, scope, issue_id) do
    if Map.has_key?(operator.holds, issue_id) or not Map.has_key?(scoped_controls(operator, scope, "holds"), issue_id) do
      %{operator | holds: Map.delete(operator.holds, issue_id)}
    else
      update_scoped_controls(operator, scope, "holds", &Map.delete(&1, issue_id))
    end
  end

  defp scoped_controls(operator, scope, kind), do: get_in(operator, [:raw_controls, scope, kind]) || %{}

  defp update_scoped_controls(operator, scope, kind, update), do: update_scope(operator, scope, &Map.update!(&1, kind, update))

  defp update_scope(operator, scope, update) do
    stores = Map.get(operator, :raw_controls, %{})
    controls = update.(Map.get(stores, scope, %{"holds" => %{}, "instructions" => %{}}))

    stores =
      if controls == %{"holds" => %{}, "instructions" => %{}},
        do: Map.delete(stores, scope),
        else: Map.put(stores, scope, controls)

    replace_collection(operator, :raw_controls, stores)
  end

  defp valid_instructions?(instructions) do
    Enum.all?(instructions, fn {id, text} -> is_binary(id) and is_binary(text) and byte_size(text) <= 8_000 end)
  end

  defp valid_raw_controls?(stores) when is_map(stores), do: Enum.all?(stores, &valid_raw_control?/1)
  defp valid_raw_controls?(_stores), do: false

  defp valid_raw_control?({scope, %{"holds" => holds, "instructions" => instructions} = controls})
       when is_map(holds) and is_map(instructions) do
    OperatorScope.public_id?(scope) and valid_instructions?(instructions) and
      is_boolean(Map.get(controls, "paused", false)) and Enum.all?(holds, &valid_raw_hold?(&1, scope))
  end

  defp valid_raw_control?(_store), do: false

  defp valid_raw_hold?({id, %{"reason" => "Stopped by operator", "identifier" => label, "stopped_at" => time, "scope" => scope}}, scope),
    do: is_binary(id) and is_binary(label) and is_binary(time)

  defp valid_raw_hold?(_hold, _scope), do: false

  @doc false
  @spec compact(map(), %{operations: MapSet.t(), issues: MapSet.t()}) :: map()
  def compact(state, %{operations: reserved, issues: running}) do
    operations = Map.get(state, :decision_operations, %{})
    requests = Map.get(state, :owner_requests, %{})

    {active, legacy} =
      Enum.split_with(operations, fn {id, entry} ->
        MapSet.member?(reserved, id) or not OperatorDecision.settled?(entry)
      end)

    {owners, acknowledged} = Enum.reduce(requests, {%{}, []}, &partition_request(&1, &2, running))
    {sent, holds} = Enum.split_with(state.holds, fn {_id, hold} -> get_in(hold, ["delivery", "phase"]) == "sent" end)
    base = %{state | holds: Map.new(holds)} |> replace_collection(:decision_operations, Map.new(active)) |> replace_collection(:owner_requests, owners)

    candidates =
      Enum.map(legacy, fn {id, entry} -> {:legacy, id, entry} end) ++
        Enum.map(sent, fn {id, hold} -> {:delivery, id, hold} end) ++ acknowledged

    retain(base, candidates)
  end

  defp partition_request({id, request}, {current, retired}, running) do
    if MapSet.member?(running, id) do
      {Map.put(current, id, request), retired}
    else
      history = Enum.map(Map.get(request, "history", []), &{:request, id, &1})
      current_request(id, Map.delete(request, "history"), {current, history ++ retired})
    end
  end

  defp current_request(id, %{"phase" => "acknowledged"} = request, {current, retired}),
    do: {current, [{:request, id, request} | retired]}

  defp current_request(id, request, {current, retired}), do: {Map.put(current, id, request), retired}

  defp replace_collection(state, key, collection) when map_size(collection) == 0, do: Map.delete(state, key)
  defp replace_collection(state, key, collection), do: Map.put(state, key, collection)

  defp retain(state, []), do: state

  defp retain(state, candidates) do
    budget = min(@history_bytes, @max_bytes - @reserve_bytes - byte_size(Jason.encode!(state)))

    {compacted, _, _} =
      candidates
      |> Enum.sort_by(&retention_order/1, :desc)
      |> Enum.reduce_while({state, budget, 0}, &retain_one/2)

    compacted
  end

  defp retain_one(_candidate, {_state, budget, count} = snapshot) when budget <= 0 or count >= @history_count, do: {:halt, snapshot}

  defp retain_one({kind, id, entry} = candidate, {state, budget, count} = snapshot) do
    # Cover the map key and separators in addition to the encoded record.
    cost = byte_size(Jason.encode!(entry)) + byte_size(id) + 64

    if cost <= budget,
      do: {:cont, {retain_entry(state, kind, candidate), budget - cost, count + 1}},
      else: {:cont, snapshot}
  end

  defp retention_order({kind, id, entry}) do
    time = entry["acknowledged_at"] || entry["settled_at"] || get_in(entry, ["receipt", "recorded_at"]) || get_in(entry, ["delivery", "checked_at"])
    {time, kind, id}
  end

  defp retain_entry(state, :delivery, {:delivery, id, entry}), do: put_in(state.holds[id], entry)

  defp retain_entry(state, :legacy, {:legacy, id, entry}) do
    Map.update(state, :decision_operations, %{id => entry}, &Map.put(&1, id, entry))
  end

  defp retain_entry(state, :request, {:request, id, entry}) do
    requests = Map.get(state, :owner_requests, %{})
    updated = Map.update(requests, id, entry, &Map.update(&1, "history", [entry], fn history -> history ++ [entry] end))
    Map.put(state, :owner_requests, updated)
  end

  @spec save(Path.t() | nil, map()) :: :ok | {:error, term()}
  def save(nil, _state), do: :ok

  def save(path, state) do
    directory = Path.dirname(path)
    temporary = path <> ".#{System.unique_integer([:positive])}.tmp"

    with {:ok, encoded} when byte_size(encoded) <= @max_bytes <- Jason.encode(state),
         :ok <- private_directory(directory),
         :ok <- File.chmod(directory, 0o700),
         :ok <- write_private(temporary, encoded),
         :ok <- File.rename(temporary, path) do
      :ok
    else
      {:ok, _encoded} ->
        {:error, :operator_state_too_large}

      {:error, reason} ->
        File.rm(temporary)
        {:error, reason}
    end
  end

  defp write_private(path, content) do
    with {:ok, file} <- :file.open(path, [:write, :binary, :exclusive]) do
      try do
        with :ok <- File.chmod(path, 0o600),
             :ok <- IO.binwrite(file, content) do
          :file.sync(file)
        end
      after
        :file.close(file)
      end
    end
  end

  defp private_directory(directory) do
    case File.lstat(directory) do
      {:ok, %{type: :directory}} -> :ok
      {:error, :enoent} -> File.mkdir_p(directory)
      _ -> {:error, :unsafe_operator_directory}
    end
  end
end
