defmodule SymphonyElixir.WorkflowCoordinator do
  @moduledoc "Select one ready issue for a registered Software Factory project."

  alias SymphonyElixir.{OperatorRequest, OperatorState}
  alias SymphonyElixir.Tracker.Issue

  @spec enabled?(map() | nil) :: boolean()
  def enabled?(%{"intake_owner" => "symphony", "coordinator_enabled" => true}), do: true
  def enabled?(_project), do: false

  @spec ordered([Issue.t()]) :: [Issue.t()]
  def ordered(issues), do: Enum.sort_by(issues, &order/1)

  @spec first_linear([map()]) :: map() | nil
  def first_linear(items) do
    Enum.min_by(
      items,
      fn item ->
        date =
          case DateTime.from_iso8601(item["createdAt"] || "") do
            {:ok, at, _} -> at
            _ -> nil
          end

        order(%Issue{id: item["id"], identifier: item["identifier"], priority: item["priority"], created_at: date})
      end,
      fn -> nil end
    )
  end

  @spec admission_labels?([String.t()]) :: boolean()
  def admission_labels?(labels), do: not Enum.any?(labels, &(String.downcase(String.trim(&1)) in ~w(human-decision needs-human needs-decision operator-hold do-not-start)))

  defp order(%Issue{} = issue) do
    priority = if issue.priority in 1..4, do: issue.priority, else: 5
    time = if is_struct(issue.created_at, DateTime), do: DateTime.to_unix(issue.created_at, :microsecond)
    {priority, is_nil(time), time, issue.identifier || "", issue.id || ""}
  end

  defp order(_issue), do: {5, true, nil, "", ""}

  @spec authorized_resume?(map(), String.t() | nil, String.t() | Issue.t()) :: boolean()
  def authorized_resume?(operator, scope, %Issue{} = issue) do
    case OperatorState.hold(operator, scope, issue.id) do
      %{"reason" => "resume_queued"} = hold -> current_resume?(issue, hold)
      _ -> authorized_resume?(operator, scope, issue.id)
    end
  end

  def authorized_resume?(operator, scope, id) do
    case OperatorState.hold(operator, scope, id) do
      %{"reason" => "resume_queued"} ->
        true

      %{"reason" => "awaiting_owner_reply"} ->
        match?(%{"phase" => "queued", "receipt" => %{}}, get_in(operator, [:owner_requests, id])) and
          OperatorRequest.dispatchable?(operator, id)

      _ ->
        false
    end
  end

  @spec current_resume?(Issue.t(), map()) :: boolean()
  def current_resume?(%Issue{state: state, updated_at: %DateTime{} = updated}, %{"state" => state, "revision" => time})
      when is_binary(time) do
    case DateTime.from_iso8601(time) do
      {:ok, revision, _} -> DateTime.compare(revision, updated) == :eq
      _ -> false
    end
  end

  def current_resume?(_issue, _hold), do: false

  @spec select([Issue.t()], map(), String.t() | nil, map(), (Issue.t() -> boolean())) ::
          {:ready, Issue.t()} | {:busy, String.t()} | :empty
  def select(issues, state, scope, states, eligible?) do
    holds = OperatorState.holds(state.operator, scope)
    ready_state = states["todo"]
    board = Map.new(issues, &{&1.id, &1})
    released = for {id, hold} <- holds, finished?(hold, board[id]), into: MapSet.new(), do: id
    active = for issue <- issues, issue.state_type == "started" or issue.state in [states["active"], states["review"]], do: issue.id

    occupied =
      MapSet.new(Map.keys(holds))
      |> MapSet.difference(released)
      |> MapSet.union(MapSet.new(active))
      |> MapSet.union(runtime_ids(state))
      |> Enum.sort()

    case occupied do
      [] ->
        candidates = Enum.filter(issues, &(&1.state == ready_state and not Map.has_key?(holds, &1.id) and admission_labels?(&1.labels)))
        first_ready(candidates, eligible?)

      [id] ->
        resume_or_wait(id, board, holds, state.operator, scope, eligible?)

      [first | _] ->
        {:busy, label(first, board, holds)}
    end
  end

  # A complete handoff releases the slot only while its recorded board state still matches.
  defp finished?(%{"reason" => "delivered"}, _item), do: true
  defp finished?(%{"delivery" => %{}}, _item), do: false
  defp finished?(%{"recovered" => true}, _item), do: false

  defp finished?(%{"reason" => reason}, %Issue{state_type: type})
       when reason in ["awaiting_review", "resume_queued"] and type in ["completed", "canceled"], do: true

  defp finished?(%{"reason" => "awaiting_review", "review_state" => state}, nil), do: is_binary(state)
  defp finished?(%{"reason" => "awaiting_review", "review_state" => state}, %Issue{state: state}), do: is_binary(state)
  defp finished?(_hold, _item), do: false

  defp resume_or_wait(id, board, holds, operator, scope, eligible?) do
    with %Issue{dependencies_complete: true} = item <- board[id],
         true <- admission_labels?(item.labels) and authorized_resume?(operator, scope, item) and eligible?.(item) do
      {:ready, item}
    else
      _ -> {:busy, label(id, board, holds)}
    end
  end

  defp label(id, board, holds) do
    case board[id] do
      %Issue{identifier: identifier} -> identifier
      _ -> get_in(holds, [id, "identifier"]) || id
    end
  end

  defp runtime_ids(state) do
    ids =
      Map.keys(state.running) ++
        Map.keys(state.retry_attempts) ++
        Map.keys(state.blocked) ++
        Map.keys(Map.get(state.operator, :owner_requests, %{}) |> Map.reject(fn {_id, r} -> r["phase"] == "acknowledged" end))

    MapSet.union(MapSet.new(ids), state.claimed)
  end

  defp first_ready(issues, eligible?) do
    case Enum.find(ordered(issues), &(&1.dependencies_complete and eligible?.(&1))) do
      nil -> :empty
      issue -> {:ready, issue}
    end
  end
end
