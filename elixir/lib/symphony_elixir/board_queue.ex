defmodule SymphonyElixir.BoardQueue do
  @moduledoc """
  Guards an operator's explicit Backlog-to-Todo move against fresh Linear evidence.
  """

  alias SymphonyElixir.Linear.Client
  alias SymphonyElixir.{OperatorBoard, OperatorScope, Project, ProjectWorkflowSettings, WorkflowCoordinator}

  @issue """
  query SymphonyBoardMoveIssue($id: String!) {
    issue(id: $id) {
      id identifier updatedAt project { slugId } state { id name type }
      team { id states(first: 100) { nodes { id name type } pageInfo { hasNextPage } } }
      inverseRelations(first: 50) { nodes { type issue { state { name type } } } pageInfo { hasNextPage } }
      labels(first: 100) { nodes { name } pageInfo { hasNextPage } }
      comments(first: 50) { nodes { id body updatedAt } pageInfo { hasNextPage } }
    }
  }
  """
  @move """
  mutation SymphonyBoardMoveToTodo($id: String!, $state: String!) {
    issueUpdate(id: $id, input: {stateId: $state}) { success }
  }
  """

  @spec names(map() | nil) :: {String.t(), String.t()}
  def names(project) do
    states = get_in(project || %{}, ["delivery_policy", "states"]) || %{}
    {Map.get(states, "backlog", "Backlog"), Map.get(states, "todo", "Todo")}
  end

  @spec blocker(map(), String.t(), [String.t()]) :: atom() | nil
  def blocker(issue, workpad, terminal) do
    with {:ok, labels} <- full_nodes(issue, "labels"),
         {:ok, relations} <- full_nodes(issue, "inverseRelations"),
         {:ok, _} <- full_nodes(issue, "comments") do
      cond do
        OperatorBoard.decision_status(workpad) == "waiting_for_owner" -> :owner
        blocked_workpad?(workpad) -> :checkpoint
        not WorkflowCoordinator.admission_labels?(Enum.map(labels, &(&1["name"] || ""))) -> :label
        Enum.any?(relations, &unfinished?(&1, terminal)) -> :dependency
        true -> nil
      end
    else
      _ -> :incomplete
    end
  end

  defp blocked_workpad?(workpad) do
    Regex.match?(~r/^### (?:Durable capability blocker|Blocker)[ \t]*\n/m, workpad)
  end

  defp unfinished?(%{"type" => "blocks", "issue" => issue}, terminal) do
    state = issue && issue["state"]
    state["type"] not in ["completed", "canceled"] && state["name"] not in terminal
  end

  defp unfinished?(%{"type" => "blocks"}, _), do: true
  defp unfinished?(_, _), do: false

  defp full_nodes(record, key) do
    case record[key] do
      %{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => false}} when is_list(nodes) -> {:ok, nodes}
      _ -> :incomplete
    end
  end

  @spec move(map(), map(), map(), map() | nil, keyword()) :: :ok | {:error, atom()}
  def move(item, scope, tracker, project, opts \\ []) do
    query = Keyword.get(opts, :query, &private_query(tracker, &1, &2))
    current? = Keyword.get(opts, :current?, fn -> OperatorScope.capture() == {:ok, scope, tracker} && Project.current() == project end)
    {backlog, todo} = names(project)

    with true <- current?.() and ProjectWorkflowSettings.admissible?(project),
         {:ok, issue} <- read_issue(query, item, scope),
         :ok <- verify_backlog(issue, item, backlog, tracker.terminal_states),
         {:ok, target} <- todo_state(issue, todo),
         true <- current?.() and ProjectWorkflowSettings.admissible?(project) do
      query.(@move, %{"id" => item.id, "state" => target})
      confirm(query, item, scope, target, current?)
    else
      false -> {:error, :scope_unavailable}
      {:error, _} = error -> error
    end
  end

  defp read_issue(query, item, scope) do
    case query.(@issue, %{"id" => item.id}) do
      {:ok, %{"data" => %{"issue" => %{"id" => id, "identifier" => name, "project" => %{"slugId" => slug}} = issue}} = response}
      when id == item.id and name == item.identifier and slug == scope.tracker_project ->
        if response["errors"] in [nil, []], do: {:ok, issue}, else: {:error, :board_unavailable}

      _ ->
        {:error, :board_unavailable}
    end
  end

  defp verify_backlog(%{"updatedAt" => revision, "state" => %{"name" => backlog, "type" => "backlog"}} = issue, %{revision: revision}, backlog, terminal) do
    workpad = OperatorBoard.board_workpad(issue)
    if is_nil(blocker(issue, workpad, terminal)), do: :ok, else: {:error, :board_issue_blocked}
  end

  defp verify_backlog(_, _, _, _), do: {:error, :stale_target}

  defp todo_state(issue, todo) do
    with team when is_map(team) <- issue["team"],
         {:ok, states} <- full_nodes(team, "states"),
         [%{"id" => id, "type" => "unstarted"}] when is_binary(id) and id != "" <- Enum.filter(states, &(&1["name"] == todo)) do
      {:ok, id}
    else
      _ -> {:error, :todo_state_unavailable}
    end
  end

  defp confirm(query, item, scope, target, current?) do
    with true <- current?.(),
         {:ok, %{"state" => %{"id" => ^target}}} <- read_issue(query, item, scope) do
      :ok
    else
      _ -> {:error, :board_move_unconfirmed}
    end
  end

  defp private_query(tracker, query, vars) do
    Client.graphql(query, vars,
      tracker_settings: tracker,
      request_fun: fn payload, headers ->
        Req.post(tracker.endpoint, json: payload, headers: headers, retry: false, redirect: false, receive_timeout: 5_000)
      end
    )
  end
end
