defmodule SymphonyElixir.OperatorDecision do
  @moduledoc """
  Journals a verified owner answer before updating its Linear checkpoint and queue state.
  """

  require Logger

  alias SymphonyElixir.{Config, OperatorBoard, OperatorScope, OperatorTelegram, OperatorVerification, Orchestrator}
  alias SymphonyElixir.Linear.Client

  @issue_query """
  query SymphonyOwnerDecisionIssue($id: String!) {
    issue(id: $id) {
      id identifier title description updatedAt archivedAt priority estimate dueDate branchName
      project { id slugId } state { id name type } assignee { id }
      parent { id } cycle { id } projectMilestone { id }
      team { id states { nodes { id name } } }
      labels(first: 100) { nodes { id name } pageInfo { hasNextPage } }
      comments(first: 100) { nodes { id body updatedAt } pageInfo { hasNextPage } }
      inverseRelations(first: 100) {
        nodes { type issue { id state { name type } } }
        pageInfo { hasNextPage }
      }
    }
  }
  """
  @receipt_query """
  query SymphonyOwnerDecisionReceipt($id: ID!) {
    comments(filter: {id: {eq: $id}}, first: 2) {
      nodes { id body issue { id } }
      pageInfo { hasNextPage }
    }
  }
  """
  @receipt_create """
  mutation SymphonyOwnerDecisionRecord($id: String!, $issue: String!, $body: String!) {
    commentCreate(input: {id: $id, issueId: $issue, body: $body}) { success }
  }
  """
  @workpad_update """
  mutation SymphonyOwnerDecisionResolve($id: String!, $body: String!) {
    commentUpdate(id: $id, input: {body: $body}) { success }
  }
  """
  @issue_update """
  mutation SymphonyOwnerDecisionQueue($id: String!, $state: String!) {
    issueUpdate(id: $id, input: {stateId: $state}) { success }
  }
  """
  @labels_update """
  mutation SymphonyOwnerDecisionLabels($id: String!, $labels: [String!]!) {
    issueUpdate(id: $id, input: {labelIds: $labels}) { success }
  }
  """

  @spec parse(String.t()) :: {:ok, map()} | :none | {:error, atom()}
  def parse(body) when is_binary(body) do
    case Regex.run(~r/(?:^|\n)-?[ \t]*Decision status:[ \t]*([^\n]+)/i, body) do
      [_, status] -> parse_current(body, status |> String.trim() |> String.downcase())
      _ -> :none
    end
  end

  def parse(_body), do: {:error, :invalid_decision}

  defp parse_current(_body, status) when status in ["resolved", "none"], do: :none

  defp parse_current(body, status) when status in ["waiting for owner", "waiting_for_owner"] do
    with 1 <- length(Regex.scan(~r/^```symphony-decision[ \t]*\r?$/m, body)),
         [[_, json]] <- Regex.scan(~r/^```symphony-decision[ \t]*\r?\n(.*?)\r?\n```[ \t]*$/ms, body),
         {:ok, value} <- Jason.decode(json),
         {:ok, decision} <- validate_numbered(value) do
      {:ok, Map.put(decision, :digest, digest(Map.delete(decision, :recommended)))}
    else
      _ -> {:error, :invalid_decision}
    end
  end

  defp parse_current(_body, _status), do: {:error, :invalid_decision_status}

  @doc false
  @spec validate_numbered(term()) :: {:ok, map()} | {:error, :invalid_decision}
  def validate_numbered(%{"id" => id, "question" => question, "options" => options} = value) do
    recommended = Map.get(value, "recommended")

    with true <- Map.keys(value) -- ["id", "question", "options", "recommended"] == [],
         true <- is_binary(id) and Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,79}\z/, id),
         true <- text?(question, 400),
         true <- is_list(options) and length(options) in 2..3,
         true <- Enum.with_index(options, 1) |> Enum.all?(&valid_option?/1),
         true <- recommended == nil or recommended in Enum.map(options, & &1["id"]),
         true <- display_length(question, options) <= 3_300 do
      {:ok,
       %{
         id: id,
         question: question,
         options: Enum.map(options, &%{id: &1["id"], label: &1["label"], description: &1["description"]}),
         recommended: recommended
       }}
    else
      _ -> {:error, :invalid_decision}
    end
  end

  def validate_numbered(_value), do: {:error, :invalid_decision}

  defp valid_option?({%{"id" => id, "label" => label, "description" => description} = option, index}) do
    Map.keys(option) -- ["id", "label", "description"] == [] and id == Integer.to_string(index) and
      text?(label, 80) and text?(description, 700)
  end

  defp valid_option?(_option), do: false

  defp text?(value, limit),
    do:
      is_binary(value) and String.valid?(value) and String.trim(value) != "" and String.length(value) <= limit and
        not String.contains?(value, [<<0>>, "```"])

  defp display_length(question, options) do
    text = Enum.map_join(options, "\n\n", &"#{&1["id"]}. #{&1["label"]}\n#{&1["description"]}")
    div(byte_size(:unicode.characters_to_binary(question <> "\n\n" <> text, :utf8, {:utf16, :little})), 2)
  end

  @steps ~w(receipt labels workpad queue)
  @item_fields ~w(id identifier workpad_id workpad workpad_updated_at revision host_receipt_required)a
  @guard_fields ~w(id identifier title description archivedAt project team priority estimate dueDate branchName assignee parent cycle projectMilestone)
  @browser "local browser operator"
  @telegram "paired Telegram operator"
  @known_queue_blocks ~w(dependencies_pending host_verification_required issue_held issue_held_or_active todo_state_unavailable)

  @spec address(map(), keyword()) :: {:ok, map()} | {:error, atom()}
  def address(item, opts \\ []) do
    with {:ok, context} <- context(item, opts) do
      {:ok, request_address(context)}
    end
  end

  @spec submit(map(), String.t(), :browser | :telegram, keyword()) :: {:ok, map()} | {:error, term()}
  def submit(item, option_id, source, opts \\ []) when source in [:browser, :telegram] do
    with {:ok, context} <- context(item, opts),
         true <- Enum.any?(context.decision.options, &(&1.id == option_id)) do
      context = %{context | operation_id: operation_id(context)}
      operation = initial_operation(context, option_id, source)
      result = locked(context, &submit_locked(&1, operation))
      log_submission(context, source, result)

      if source == :browser and match?({:ok, _}, result) do
        OperatorTelegram.decision_operation(elem(result, 1))
      end

      result
    else
      false -> {:error, :invalid_decision}
      error -> error
    end
  end

  defp log_submission(context, source, result) do
    {status, winner} =
      case result do
        {:ok, view} -> {view.status, get_in(view, [:receipt, :source])}
        _ -> {:rejected, nil}
      end

    issue = if OperatorScope.public_id?(context.item.id), do: context.item.id

    Logger.info(
      "operator_owner_decision operation_id=#{context.operation_id} issue_id=#{issue} source=#{source} " <>
        "status=#{status} winning_channel=#{winner}"
    )
  end

  @spec choose(map(), String.t(), keyword()) :: {:ok, :queued} | {:ok, :recorded, atom()} | {:error, term()}
  def choose(item, option_id, opts \\ []) do
    case submit(item, option_id, :telegram, opts) do
      {:ok, %{reason: :answer_receipt_conflict}} -> {:error, :answer_receipt_conflict}
      {:ok, %{receipt: %{answer: answer}}} when answer != option_id -> {:error, :decision_already_answered}
      {:ok, %{queue: :confirmed}} -> {:ok, :queued}
      {:ok, %{receipt: receipt, reason: reason}} when is_map(receipt) -> {:ok, :recorded, reason}
      {:ok, %{reason: reason}} -> {:error, reason}
      error -> error
    end
  end

  @spec reconcile(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def reconcile(operation_id, opts \\ []) do
    with {:ok, operation} <- load_operation(operation_id, opts),
         {:ok, context} <- stored_context(operation, opts) do
      locked(context, &resume_operation(&1, operation_id, opts))
    end
  end

  defp resume_operation(context, id, opts) do
    with {:ok, latest} <- load_operation(id, opts), do: advance(context, latest, true)
  end

  @spec operation(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def operation(id, opts \\ []) do
    with {:ok, operation} <- load_operation(id, opts), do: {:ok, view(operation)}
  end

  @spec operations(keyword()) :: {:ok, [map()]} | {:error, term()}
  def operations(opts \\ []) do
    with {:ok, scope} <- current_scope(opts),
         {:ok, operations} <- Orchestrator.operator_control(server(opts), :decision_operation_list, %{"scope" => scope.id}) do
      {:ok, operations |> Enum.map(&view/1) |> Enum.sort_by(& &1.operation_id)}
    end
  end

  defp context(item, opts) do
    with {:ok, decision} <- validated_item(item),
         {:ok, scope, tracker} <- decision_context_scope(opts),
         true <- scope.tracker_project == tracker.project_slug do
      {:ok,
       %{
         item: Map.take(item, @item_fields),
         decision: decision,
         scope: scope,
         scope_fun: fn -> current_scope(opts) end,
         token: nil,
         operation_id: nil,
         receipt_id: receipt_id(tracker.project_slug, item, decision),
         original_digest: digest(item.workpad),
         orchestrator: server(opts),
         query: Keyword.get_lazy(opts, :query, fn -> private_query(tracker) end),
         runtime: Keyword.get(opts, :runtime, fn -> runtime_snapshot(tracker.kind, server(opts), scope.id) end),
         board: Keyword.get(opts, :board, fn -> OperatorBoard.snapshot_for(scope.id) end),
         verification: Keyword.get(opts, :verification, &OperatorVerification.bound_receipt/1),
         refresh: Keyword.get(opts, :refresh, &OperatorBoard.refresh/0),
         opts: opts
       }}
    else
      false -> {:error, :scope_unavailable}
      error -> error
    end
  end

  defp runtime_snapshot("memory", server, _scope), do: Orchestrator.snapshot(server, 5_000)
  defp runtime_snapshot("linear", server, scope), do: Orchestrator.scoped_snapshot(server, 5_000, scope)

  defp validated_item(item) when is_map(item) do
    keys = ~w(id identifier workpad_id workpad workpad_updated_at revision)a

    with true <- Enum.all?(keys, &is_binary(Map.get(item, &1))),
         {:ok, decision} <- parse(item.workpad),
         true <- Map.get(item, :decision) == decision do
      {:ok, decision}
    else
      _ -> {:error, :invalid_decision}
    end
  end

  defp validated_item(_item), do: {:error, :invalid_decision}

  defp receipt_id(project, item, decision) do
    uuid(%{project: project, issue: item.id, workpad: item.workpad_id, decision: decision.digest})
  end

  defp stored_context(operation, opts) do
    item = Map.new(@item_fields, &{&1, operation["item"][Atom.to_string(&1)]})

    with {:ok, decision} <- parse(item.workpad),
         {:ok, context} <- context(Map.put(item, :decision, decision), opts),
         true <- context.scope.id == operation["scope"] and context.receipt_id == operation["receipt_id"] do
      {:ok, %{context | operation_id: operation["id"]}}
    else
      error = {:error, _} -> error
      _ -> {:error, :decision_operation_scope_mismatch}
    end
  end

  defp private_query(tracker) do
    fn query, variables ->
      Client.graphql(query, variables,
        tracker_settings: tracker,
        request_fun: fn payload, headers ->
          case Req.post(tracker.endpoint, json: payload, headers: headers, retry: false, redirect: false, receive_timeout: 15_000) do
            {:ok, %{status: 200} = result} -> {:ok, result}
            {:ok, result} -> {:ok, %{result | body: nil}}
            {:error, _reason} -> {:error, :decision_provider_unavailable}
          end
        end
      )
    end
  end

  defp server(opts), do: Keyword.get(opts, :orchestrator, Orchestrator)

  defp current_scope(opts) do
    with {:ok, scope} <- Keyword.get(opts, :scope, &OperatorScope.current/0).(),
         :ok <- validate_expected_scope(scope, opts),
         do: {:ok, scope}
  end

  defp decision_context_scope(opts) do
    if Keyword.has_key?(opts, :scope) do
      with {:ok, scope} <- current_scope(opts), do: {:ok, scope, Config.settings!().tracker}
    else
      with {:ok, scope, tracker} <- OperatorScope.capture(),
           :ok <- validate_expected_scope(scope, opts),
           do: {:ok, scope, tracker}
    end
  end

  defp validate_expected_scope(%{id: scope_id}, opts) do
    if Keyword.get(opts, :expected_scope) in [nil, scope_id], do: :ok, else: {:error, :scope_unavailable}
  end

  defp request_address(context) do
    %{
      "scope" => context.scope.id,
      "operation_id" => operation_id(context),
      "issue_id" => context.item.id,
      "request_id" => context.decision.id,
      "decision_digest" => context.decision.digest,
      "workpad_id" => context.item.workpad_id,
      "workpad_revision" => context.item.workpad_updated_at,
      "workpad_digest" => context.original_digest,
      "issue_revision" => context.item.revision
    }
  end

  defp operation_id(context), do: uuid({context.scope.id, context.receipt_id})

  defp initial_operation(context, option_id, source) do
    address = request_address(context)

    %{
      "id" => context.operation_id,
      "scope" => context.scope.id,
      "item" => Map.new(context.item, fn {key, value} -> {Atom.to_string(key), value} end),
      "address" => address,
      "decision" => json_decision(context.decision),
      "receipt_id" => context.receipt_id,
      "intent" => receipt_payload(context, option_id, source),
      "completed" => [],
      "pending" => nil,
      "confirmed" => nil,
      "receipt" => nil,
      "reason" => nil,
      "conflict" => false
    }
  end

  defp locked(context, fun) do
    issue_id = context.item.id

    case Orchestrator.decision_reservation(context.orchestrator, :acquire, issue_id, context.operation_id) do
      {:ok, token} ->
        try do
          fun.(%{context | token: token})
        after
          Orchestrator.decision_reservation(context.orchestrator, :release, issue_id, token)
          context.refresh.()
        end

      {:error, :decision_busy} ->
        case operation(context.operation_id, context.opts) do
          {:ok, result} -> {:ok, result}
          _ -> {:error, :decision_busy}
        end

      error ->
        error
    end
  catch
    :exit, _ -> {:error, :decision_service_unavailable}
  end

  defp submit_locked(context, proposed) do
    case load_operation(context.operation_id, context.opts) do
      {:ok, existing} ->
        apply_existing_submission(context, existing)

      {:error, :decision_operation_not_found} ->
        advance(context, proposed, true)

      error ->
        error
    end
  end

  defp apply_existing_submission(context, existing) do
    with {:ok, original} <- stored_context(existing, context.opts) do
      address = request_address(context)

      cond do
        address == existing["address"] ->
          advance(%{original | token: context.token}, existing, true)

        address["workpad_digest"] != original.original_digest or
            address["workpad_revision"] != original.item.workpad_updated_at ->
          {:ok, view(%{existing | "reason" => "workpad_changed", "conflict" => true})}

        true ->
          {:ok, view(existing)}
      end
    end
  end

  defp load_operation(id, opts) do
    with true <- valid_uuid?(id),
         {:ok, scope} <- current_scope(opts) do
      Orchestrator.operator_control(server(opts), :decision_operation_get, %{"id" => id, "scope" => scope.id})
    else
      false -> {:error, :decision_operation_not_found}
      error -> error
    end
  end

  defp advance(context, operation, write?) do
    case observe(context) do
      {:ok, snapshot} ->
        apply_observation(context, operation, snapshot, write?)

      {:error, reason, receipt} ->
        observation_failed(context, operation, receipt, reason)
    end
  end

  defp observe(context) do
    with :ok <- ensure_scope(context),
         {:ok, receipt} <- fetch_receipt(context) do
      with {:ok, issue} <- fetch_issue(context),
           {:ok, image} <- fingerprint(context, issue) do
        {:ok, %{issue: issue, image: image, receipt: receipt}}
      else
        {:error, reason} -> {:error, reason, receipt}
      end
    else
      {:error, reason} -> {:error, reason, nil}
    end
  end

  defp apply_observation(context, operation, snapshot, write?) do
    operation = Map.put(operation, "observed", observation(snapshot))

    cond do
      operation["receipt"] != nil and operation["receipt"] != snapshot.receipt ->
        conflict(context, operation, :answer_receipt_conflict)

      operation["conflict"] ->
        {:ok, view(operation)}

      operation["pending"] != nil ->
        settle(context, operation, snapshot, write?)

      operation["confirmed"] != nil and operation["confirmed"] != snapshot.image ->
        conflict(context, operation, changed_reason(operation["confirmed"], snapshot.image))

      true ->
        next_step(context, operation, snapshot)
    end
  end

  defp settle(context, operation, snapshot, write?) do
    pending = operation["pending"]
    step = pending["step"]

    cond do
      postimage?(context, pending, snapshot) ->
        confirm(context, operation, snapshot, step)

      preimage?(pending, snapshot) and write? ->
        write_pending(context, operation)

      preimage?(pending, snapshot) ->
        unavailable(context, operation, snapshot.receipt, pending_reason(step))

      true ->
        operation = retain_receipt(context, operation, snapshot.receipt)
        conflict(context, operation, changed_reason(conflict_baseline(pending, snapshot.image), snapshot.image))
    end
  end

  defp preimage?(%{"step" => "receipt", "before" => before}, %{receipt: nil, image: before}), do: true
  defp preimage?(%{"step" => "receipt"}, _snapshot), do: false
  defp preimage?(%{"before" => before}, %{image: before}), do: true
  defp preimage?(_pending, _snapshot), do: false

  defp postimage?(context, pending, snapshot) do
    ignored = if pending["step"] == "workpad", do: ["issue_revision", "workpad_revision"], else: ["issue_revision"]
    same_effect = Map.drop(snapshot.image, ignored) == Map.drop(pending["after"], ignored)

    same_effect and
      if pending["step"] == "receipt",
        do: same_original_receipt?(context, snapshot.receipt) and snapshot.receipt["original_issue_revision"] == pending["before"]["issue_revision"],
        else: snapshot.receipt != nil
  end

  defp conflict_baseline(%{"step" => "workpad", "after" => %{"workpad_digest" => body} = expected}, %{"workpad_digest" => body} = observed),
    do: Map.put(expected, "workpad_revision", observed["workpad_revision"])

  defp conflict_baseline(%{"step" => "queue", "after" => %{"state" => state} = expected}, %{"state" => state}), do: expected
  defp conflict_baseline(pending, _observed), do: pending["before"]

  defp next_step(context, operation, snapshot) do
    case @steps -- operation["completed"] do
      [] ->
        {:ok, view(operation)}

      [step | _] ->
        case prepare_step(context, operation, snapshot, step) do
          :already_confirmed -> confirm(context, operation, snapshot, step)
          {:write, expected} -> stage(context, operation, snapshot, step, expected)
          {:error, reason} -> blocked(context, operation, reason)
          {:conflict, reason} -> conflict(context, retain_receipt(context, operation, snapshot.receipt), reason)
        end
    end
  end

  defp prepare_step(context, _operation, %{receipt: nil, issue: issue, image: image}, "receipt") do
    if original_checkpoint?(context, issue) and issue["updatedAt"] == context.item.revision,
      do: {:write, image},
      else: {:error, :checkpoint_changed}
  end

  defp prepare_step(context, _operation, snapshot, "receipt") do
    if same_original_receipt?(context, snapshot.receipt) and answer_checkpoint?(context, snapshot) and
         snapshot.image["issue_revision"] == context.item.revision,
       do: :already_confirmed,
       else: {:conflict, :workpad_changed}
  end

  defp prepare_step(context, _operation, %{image: image} = snapshot, "labels") do
    labels = Enum.reject(image["labels"], &decision_label?/1)

    cond do
      not answer_checkpoint?(context, snapshot) -> {:conflict, :workpad_changed}
      labels == image["labels"] -> :already_confirmed
      image["state"]["type"] != "backlog" -> {:conflict, :issue_state_changed}
      true -> {:write, %{image | "labels" => labels}}
    end
  end

  defp prepare_step(context, _operation, %{issue: issue, image: image, receipt: receipt}, "workpad") do
    expected = digest(resolved_body(context, receipt))

    cond do
      image["workpad_digest"] == expected -> :already_confirmed
      original_checkpoint?(context, issue) -> {:write, %{image | "workpad_digest" => expected}}
      true -> {:conflict, :workpad_changed}
    end
  end

  defp prepare_step(context, _operation, %{issue: issue, image: image, receipt: receipt}, "queue") do
    todo = todo_state(issue)

    with true <- is_binary(todo),
         :ok <- queue_ready(context, issue, receipt) do
      expected = %{"id" => todo, "name" => "Todo", "type" => "unstarted"}

      if image["state"] == expected,
        do: :already_confirmed,
        else: {:write, %{image | "state" => expected}}
    else
      false -> {:error, :todo_state_unavailable}
      error -> error
    end
  end

  defp stage(context, operation, snapshot, step, expected) do
    entry =
      operation
      |> Map.put("pending", %{"step" => step, "before" => snapshot.image, "after" => expected})
      |> Map.put("reason", Atom.to_string(pending_reason(step)))

    with :ok <- persist(context, entry) do
      write_pending(context, entry)
    end
  end

  defp write_pending(context, operation) do
    case observe(context) do
      {:ok, snapshot} ->
        pending = operation["pending"]

        if preimage?(pending, snapshot) and operation["receipt"] == snapshot.receipt do
          mutate(context, operation, snapshot)
        else
          apply_observation(context, operation, snapshot, false)
        end

      {:error, reason, receipt} ->
        observation_failed(context, operation, receipt, reason)
    end
  end

  defp observation_failed(context, operation, receipt, reason) when reason in [:issue_scope_changed, :answer_receipt_conflict],
    do: conflict(context, retain_receipt(context, operation, receipt), reason)

  defp observation_failed(context, operation, receipt, reason), do: unavailable(context, operation, receipt, reason)

  defp mutate(context, operation, snapshot) do
    %{"step" => step, "after" => expected} = operation["pending"]

    with {:write, ^expected} <- prepare_step(context, operation, snapshot, step),
         :ok <- ensure_scope(context),
         :ok <- Orchestrator.decision_reservation(context.orchestrator, :validate, context.item.id, context.token) do
      {query, variables} = mutation(context, operation, snapshot)
      context.query.(query, variables)
      advance(context, operation, false)
    else
      {:error, reason} -> unavailable(context, operation, snapshot.receipt, reason)
      _ -> conflict(context, operation, :checkpoint_changed)
    end
  end

  defp mutation(context, %{"pending" => %{"step" => "receipt"}, "intent" => intent}, _snapshot) do
    {@receipt_create, %{"id" => context.receipt_id, "issue" => context.item.id, "body" => receipt_body(context, intent)}}
  end

  defp mutation(context, %{"pending" => %{"step" => "labels", "after" => expected}}, _snapshot) do
    {@labels_update, %{"id" => context.item.id, "labels" => Enum.map(expected["labels"], & &1["id"])}}
  end

  defp mutation(context, %{"pending" => %{"step" => "workpad"}}, snapshot) do
    {@workpad_update, %{"id" => context.item.workpad_id, "body" => resolved_body(context, snapshot.receipt)}}
  end

  defp mutation(context, %{"pending" => %{"step" => "queue", "after" => expected}}, _snapshot) do
    {@issue_update, %{"id" => context.item.id, "state" => get_in(expected, ["state", "id"])}}
  end

  defp confirm(context, operation, snapshot, step) do
    entry =
      operation
      |> Map.put("pending", nil)
      |> Map.put("confirmed", snapshot.image)
      |> Map.put("receipt", snapshot.receipt)
      |> Map.put("reason", nil)
      |> Map.update!("completed", &(&1 ++ [step]))

    with :ok <- persist(context, entry) do
      if step == "queue", do: {:ok, view(entry)}, else: advance(context, entry, true)
    end
  end

  defp unavailable(context, operation, receipt, reason) do
    operation = retain_receipt(context, operation, receipt)

    if saved?(operation) do
      retain_status(context, operation, reason)
    else
      {:error, reason}
    end
  end

  defp blocked(context, operation, reason) do
    if saved?(operation), do: retain_status(context, operation, reason), else: {:error, reason}
  end

  defp retain_status(context, operation, reason), do: finish(context, %{operation | "reason" => Atom.to_string(reason)})

  defp conflict(context, operation, reason) do
    entry = %{operation | "pending" => nil, "reason" => Atom.to_string(reason), "conflict" => true}
    if saved?(operation), do: finish(context, entry), else: {:error, reason}
  end

  defp finish(context, entry) do
    with :ok <- persist(context, entry), do: {:ok, view(entry)}
  end

  defp persist(context, entry) do
    entry = if settled?(entry), do: Map.put_new(entry, "settled_at", DateTime.utc_now() |> DateTime.to_iso8601()), else: Map.delete(entry, "settled_at")
    params = %{"entry" => entry, "token" => context.token}

    case Orchestrator.operator_control(context.orchestrator, :decision_operation_put, params) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp saved?(operation), do: operation["pending"] != nil or operation["completed"] != [] or operation["receipt"] != nil

  defp retain_receipt(_context, %{"receipt" => receipt} = operation, _new) when is_map(receipt), do: operation

  defp retain_receipt(context, operation, receipt) do
    if receipt != nil and (same_original_receipt?(context, receipt) or operation["pending"] == nil),
      do: %{operation | "receipt" => receipt},
      else: operation
  end

  defp pending_reason("receipt"), do: :answer_receipt_unconfirmed
  defp pending_reason("labels"), do: :answer_labels_unconfirmed
  defp pending_reason("workpad"), do: :workpad_update_unconfirmed
  defp pending_reason("queue"), do: :queue_update_unconfirmed

  defp ensure_scope(context) do
    case context.scope_fun.() do
      {:ok, %{id: id}} when id == context.scope.id -> :ok
      _ -> {:error, :decision_operation_scope_mismatch}
    end
  end

  defp fetch_issue(context) do
    case read(context, @issue_query, %{"id" => context.item.id}) do
      {:ok, %{"data" => %{"issue" => issue}}} when is_map(issue) ->
        verify_issue(context, issue)

      _ ->
        {:error, :issue_refresh_failed}
    end
  end

  defp verify_issue(context, issue) do
    same_scope? = issue["id"] == context.item.id and get_in(issue, ["project", "slugId"]) == context.scope.tracker_project

    cond do
      not same_scope? or issue["archivedAt"] != nil ->
        {:error, :issue_scope_changed}

      not Map.has_key?(issue, "archivedAt") or not comments_complete?(issue) ->
        {:error, :issue_refresh_failed}

      true ->
        {:ok, issue}
    end
  end

  defp fetch_receipt(context) do
    case read(context, @receipt_query, %{"id" => context.receipt_id}) do
      {:ok, %{"data" => %{"comments" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}}}}} ->
        {:ok, nil}

      {:ok, %{"data" => %{"comments" => %{"nodes" => [receipt], "pageInfo" => %{"hasNextPage" => false}}}}} ->
        validate_receipt(context, receipt)

      _ ->
        {:error, :answer_receipt_unavailable}
    end
  end

  defp read(context, query, variables) do
    case context.query.(query, variables) do
      {:ok, %{"errors" => errors}} when errors != [] -> {:error, :incomplete_response}
      result -> result
    end
  end

  defp fingerprint(context, issue) do
    workpad = latest_workpad(issue)
    state = issue["state"]

    with true <- labels_complete?(issue),
         true <- dependencies_complete?(issue),
         %{"id" => state_id, "name" => state_name, "type" => type}
         when is_binary(state_id) and is_binary(state_name) and is_binary(type) <- state,
         revision when is_binary(revision) <- issue["updatedAt"] do
      {:ok,
       %{
         "issue_revision" => revision,
         "state" => Map.take(state, ["id", "name", "type"]),
         "labels" => Enum.sort_by(issue["labels"]["nodes"], & &1["id"]),
         "workpad_id" => workpad["id"],
         "workpad_revision" => workpad["updatedAt"],
         "workpad_digest" => digest(workpad["body"]),
         "guards" => digest({Map.take(issue, @guard_fields), Enum.sort(issue["inverseRelations"]["nodes"])}),
         "comments" => other_comments_digest(context, issue, workpad)
       }}
    else
      false -> {:error, if(labels_complete?(issue), do: :dependencies_pending, else: :answer_labels_unconfirmed)}
      _ -> {:error, :issue_refresh_failed}
    end
  end

  defp other_comments_digest(context, issue, workpad) do
    issue["comments"]["nodes"]
    |> Enum.reject(&(&1["id"] in [context.receipt_id, workpad["id"]]))
    |> Enum.sort_by(& &1["id"])
    |> digest()
  end

  defp observation(%{image: image}), do: Map.take(image, ["state", "workpad_id", "workpad_revision", "issue_revision"])

  defp changed_reason(before, actual) do
    cond do
      Map.take(before, ~w(workpad_id workpad_revision workpad_digest)) != Map.take(actual, ~w(workpad_id workpad_revision workpad_digest)) ->
        :workpad_changed

      before["state"] != actual["state"] ->
        :issue_state_changed

      true ->
        :checkpoint_changed
    end
  end

  defp original_checkpoint?(context, issue) do
    workpad = latest_workpad(issue)

    issue["archivedAt"] == nil and issue["identifier"] == context.item.identifier and
      get_in(issue, ["state", "type"]) == "backlog" and get_in(issue, ["state", "name"]) == "Backlog" and
      workpad["id"] == context.item.workpad_id and workpad["body"] == context.item.workpad and
      workpad["updatedAt"] == context.item.workpad_updated_at
  end

  defp answer_checkpoint?(context, %{issue: issue, receipt: receipt}) do
    original_checkpoint?(context, issue) or resolved_checkpoint?(context, issue, receipt)
  end

  defp resolved_checkpoint?(context, issue, receipt) do
    workpad = latest_workpad(issue)
    workpad["id"] == context.item.workpad_id and workpad["body"] == resolved_body(context, receipt)
  end

  defp receipt_payload(context, option_id, source) do
    Map.merge(receipt_identity(context), %{
      "source" => if(source == :browser, do: @browser, else: @telegram),
      "answer" => option_id,
      "original_workpad_digest" => context.original_digest,
      "original_workpad_revision" => context.item.workpad_updated_at,
      "original_issue_revision" => context.item.revision,
      "recorded_at" => DateTime.utc_now() |> DateTime.to_iso8601()
    })
  end

  defp receipt_body(context, payload) do
    selected = selected(context, payload)
    options = Enum.map_join(context.decision.options, "\n\n", &"#{&1.id}. #{&1.label}\n#{&1.description}")

    "## Owner answer\n\n#{context.decision.question}\n\n#{options}\n\n" <>
      "Selected: #{selected.id}. #{selected.label}\n#{selected.description}\n\n" <>
      "Source: #{payload["source"]}\n\n```symphony-owner-answer\n#{Jason.encode!(payload)}\n```"
  end

  defp receipt_identity(context) do
    %{
      "project" => context.scope.tracker_project,
      "issue" => context.item.id,
      "workpad" => context.item.workpad_id,
      "decision" => json_decision(context.decision)
    }
  end

  defp json_decision(decision), do: Jason.decode!(Jason.encode!(decision))

  defp selected(context, payload), do: Enum.find(context.decision.options, &(&1.id == payload["answer"]))

  defp validate_receipt(context, %{"id" => id, "issue" => %{"id" => issue_id}, "body" => body}) when is_binary(body) do
    with true <- id == context.receipt_id and issue_id == context.item.id,
         [[_, json]] <- Regex.scan(~r/^```symphony-owner-answer\n(.*?)\n```[ \t]*$/ms, body),
         {:ok, payload} when is_map(payload) <- Jason.decode(json),
         true <- valid_payload?(context, payload),
         true <- body == receipt_body(context, payload) do
      {:ok, payload}
    else
      _ -> {:error, :answer_receipt_conflict}
    end
  end

  defp validate_receipt(_context, _receipt), do: {:error, :answer_receipt_conflict}

  defp valid_payload?(context, payload) when is_map(payload) do
    permitted = ~w(answer source original_workpad_digest original_workpad_revision original_issue_revision recorded_at)

    Map.drop(payload, ["decision" | permitted]) == Map.delete(receipt_identity(context), "decision") and
      same_decision?(context, payload["decision"]) and payload["source"] in [@telegram, @browser] and
      selected(context, payload) != nil and valid_digest?(payload["original_workpad_digest"]) and
      is_binary(payload["original_workpad_revision"]) and is_binary(payload["original_issue_revision"]) and
      is_binary(payload["recorded_at"]) and match?({:ok, _, _}, DateTime.from_iso8601(payload["recorded_at"]))
  end

  defp valid_payload?(_context, _payload), do: false

  defp same_decision?(context, %{"recommended" => recommended} = decision) do
    valid_recommendation = recommended == nil or Enum.any?(context.decision.options, &(&1.id == recommended))
    valid_recommendation and Map.delete(decision, "recommended") == Map.delete(json_decision(context.decision), "recommended")
  end

  defp same_decision?(_context, _decision), do: false

  defp same_original_receipt?(_context, nil), do: false

  defp same_original_receipt?(context, receipt) do
    receipt["original_workpad_digest"] == context.original_digest and receipt["original_workpad_revision"] == context.item.workpad_updated_at
  end

  defp resolved_body(context, receipt) do
    selected = selected(context, receipt)

    "## Symphony Workpad\n\n" <>
      "Stage: Owner answer recorded\nDecision status: resolved\n" <>
      "Next action: Reconcile this answer and remaining dependencies before delivery.\n\n" <>
      "### Owner answer\n#{context.decision.question}\n\n" <>
      "#{selected.id}. #{selected.label}\n#{selected.description}\n\n" <>
      "Answer receipt: #{context.receipt_id}\n\n### Previous checkpoint\n\n#{context.item.workpad}"
  end

  defp queue_ready(context, issue, receipt) do
    cond do
      not resolved_checkpoint?(context, issue, receipt) ->
        {:error, :workpad_changed}

      issue["archivedAt"] != nil ->
        {:error, :issue_scope_changed}

      Map.take(issue["state"], ["name", "type"]) not in [%{"name" => "Backlog", "type" => "backlog"}, %{"name" => "Todo", "type" => "unstarted"}] ->
        {:error, :issue_state_changed}

      not dependencies_ready?(issue) ->
        {:error, :dependencies_pending}

      Enum.any?(issue["labels"]["nodes"], &decision_label?/1) ->
        {:error, :answer_labels_unconfirmed}

      routing_hold?(issue) ->
        {:error, :issue_held}

      true ->
        runtime_ready(context)
    end
  end

  defp runtime_ready(context) do
    with %{operator: %{error: nil, holds: holds}, running: running, retrying: retrying} = runtime <- context.runtime.(),
         hold = Map.get(holds, context.item.id),
         false <- hold != nil and hold["decision_operation_id"] != context.operation_id,
         false <- Enum.any?(running ++ retrying, &(&1.issue_id == context.item.id)),
         false <- Enum.any?(Map.get(runtime, :blocked, []), &(&1.issue_id == context.item.id)),
         %{error: nil, verifying: false, verification_error: nil} <- context.board.() do
      verify_host_receipt(context)
    else
      true -> {:error, :issue_held_or_active}
      %{operator: %{error: error}} when error != nil -> {:error, :operator_state_unavailable}
      _ -> {:error, :operator_or_verification_unavailable}
    end
  end

  defp verify_host_receipt(context) do
    required? =
      Map.get(context.item, :host_receipt_required, false) or
        OperatorBoard.host_receipt_required?(context.item.workpad)

    if required? and not match?(%{"status" => "passed"}, context.verification.(context.item)),
      do: {:error, :host_verification_required},
      else: :ok
  end

  defp todo_state(issue) do
    case Enum.filter(get_in(issue, ["team", "states", "nodes"]) || [], &(&1["name"] == "Todo")) do
      [%{"id" => id}] -> id
      _ -> nil
    end
  end

  defp comments_complete?(issue) do
    get_in(issue, ["comments", "pageInfo", "hasNextPage"]) == false and is_list(get_in(issue, ["comments", "nodes"])) and
      Enum.all?(issue["comments"]["nodes"], fn
        %{"id" => id, "body" => body, "updatedAt" => updated} -> Enum.all?([id, body, updated], &is_binary/1)
        _ -> false
      end)
  end

  defp labels_complete?(issue) do
    get_in(issue, ["labels", "pageInfo", "hasNextPage"]) == false and is_list(get_in(issue, ["labels", "nodes"])) and
      Enum.all?(issue["labels"]["nodes"], &match?(%{"id" => id, "name" => name} when is_binary(id) and is_binary(name), &1))
  end

  defp dependencies_complete?(issue) do
    get_in(issue, ["inverseRelations", "pageInfo", "hasNextPage"]) == false and is_list(get_in(issue, ["inverseRelations", "nodes"]))
  end

  defp dependencies_ready?(issue) do
    Enum.all?(issue["inverseRelations"]["nodes"], fn
      %{"type" => "blocks", "issue" => %{"state" => %{"type" => type}}} -> type in ["completed", "canceled"]
      %{"type" => "blocks"} -> false
      %{"type" => _} -> true
      _ -> false
    end)
  end

  defp routing_hold?(issue),
    do: Enum.any?(issue["labels"]["nodes"], &(String.downcase(&1["name"]) in ["operator-hold", "do-not-start", "needs-human"]))

  defp decision_label?(label), do: String.downcase(label["name"]) in ["needs-decision", "human-decision"]

  defp latest_workpad(issue) do
    issue["comments"]["nodes"]
    |> Enum.filter(&String.starts_with?(&1["body"], "## Symphony Workpad"))
    |> Enum.max_by(& &1["updatedAt"], fn -> %{} end)
  end

  defp view(operation) do
    item = operation["item"]
    decision = operation["decision"]
    receipt = operation["receipt"]
    observed = operation["observed"] || %{}
    reason = result_reason(operation["reason"])
    queue = queue_status(operation)

    %{
      operation_id: operation["id"],
      issue_id: item["id"],
      identifier: item["identifier"],
      address: operation["address"],
      kind: :legacy,
      request_id: decision["id"],
      revision: item["workpad_updated_at"],
      question: decision["question"],
      options: Enum.map(decision["options"], &%{id: &1["id"], label: &1["label"], description: &1["description"]}),
      recommended: decision["recommended"],
      status: operation_status(operation, queue),
      receipt: public_receipt(operation["receipt_id"], receipt),
      labels: if("labels" in operation["completed"], do: :confirmed, else: :pending),
      workpad: workpad_status(operation, reason),
      queue: queue,
      reason: reason,
      pending_step: result_reason(get_in(operation, ["pending", "step"])),
      observed: %{
        state: get_in(observed, ["state", "name"]),
        issue_revision: observed["issue_revision"],
        workpad_revision: observed["workpad_revision"]
      }
    }
  end

  defp workpad_status(_operation, :workpad_changed), do: :changed
  defp workpad_status(operation, _reason), do: if("workpad" in operation["completed"], do: :confirmed, else: :pending)

  defp queue_status(operation) do
    completed? = "queue" in operation["completed"]
    todo? = get_in(operation, ["observed", "state", "name"]) == "Todo"

    cond do
      operation["conflict"] and (completed? or todo?) -> :changed
      completed? -> :confirmed
      get_in(operation, ["pending", "step"]) == "queue" -> :pending
      true -> :not_queued
    end
  end

  defp operation_status(%{"conflict" => true}, _queue), do: :conflict
  defp operation_status(_operation, :confirmed), do: :queued
  defp operation_status(%{"receipt" => receipt}, _queue) when is_map(receipt), do: :answer_saved
  defp operation_status(_operation, _queue), do: :unconfirmed

  defp public_receipt(_id, nil), do: nil

  defp public_receipt(id, receipt) do
    %{id: id, answer: receipt["answer"], source: if(receipt["source"] == @telegram, do: "telegram", else: "browser"), recorded_at: receipt["recorded_at"]}
  end

  defp result_reason(nil), do: nil

  defp result_reason(reason) do
    String.to_existing_atom(reason)
  rescue
    ArgumentError -> :decision_status_unconfirmed
  end

  @doc false
  @spec settled?(map()) :: boolean()
  def settled?(%{"pending" => nil, "conflict" => true}), do: true

  def settled?(%{"pending" => nil, "receipt" => %{}, "completed" => completed} = entry) do
    completed == @steps or ("workpad" in completed and entry["reason"] in @known_queue_blocks)
  end

  def settled?(_entry), do: false

  @doc false
  @spec pending_for_issue(map(), String.t(), String.t() | nil) :: String.t() | nil
  def pending_for_issue(operator, issue_id, scope) do
    Enum.find_value(Map.get(operator, :decision_operations, %{}), fn {id, entry} ->
      if entry["item"]["id"] == issue_id and entry["pending"] != nil and (scope == nil or entry["scope"] == scope), do: id
    end)
  end

  @doc false
  @spec pending_holds(map(), String.t() | nil) :: map()
  def pending_holds(operator, scope) do
    for {id, %{"item" => item, "pending" => pending, "scope" => ^scope}} <- Map.get(operator, :decision_operations, %{}),
        pending != nil,
        into: %{} do
      {item["id"], %{"identifier" => item["identifier"], "reason" => "reconciling_owner_answer", "decision_operation_id" => id}}
    end
  end

  @doc false
  @spec valid_store?(term(), map()) :: boolean()
  def valid_store?(operations, _holds) when is_map(operations) do
    Enum.all?(operations, fn {id, entry} -> valid_entry?(id, entry) end) and
      unique_pending_issues?(operations)
  end

  def valid_store?(_operations, _holds), do: false

  defp unique_pending_issues?(operations) do
    pending = for {_id, %{"pending" => step, "scope" => scope, "item" => %{"id" => id}}} <- operations, step != nil, do: {scope, id}
    length(pending) == MapSet.size(MapSet.new(pending))
  end

  defp valid_entry?(id, %{"id" => id, "scope" => scope, "item" => item, "receipt_id" => receipt_id} = entry)
       when is_map(item) do
    with true <- valid_uuid?(id) and valid_uuid?(receipt_id) and valid_digest?(scope),
         true <- id == uuid({scope, receipt_id}),
         true <- Enum.all?(~w(id identifier workpad_id workpad workpad_updated_at revision), &is_binary(item[&1])),
         {:ok, decision} <- parse(item["workpad"]),
         true <- entry["decision"] == json_decision(decision),
         true <- valid_intent?(entry, item, decision) do
      valid_progress?(entry)
    else
      _ -> false
    end
  end

  defp valid_entry?(_id, _entry), do: false

  defp valid_intent?(%{"intent" => %{"project" => project} = intent, "receipt_id" => receipt_id} = entry, item, decision)
       when is_binary(project) do
    context = %{
      item: Map.new(@item_fields, &{&1, item[Atom.to_string(&1)]}),
      scope: %{id: entry["scope"], tracker_project: project},
      decision: decision,
      receipt_id: receipt_id,
      original_digest: digest(item["workpad"])
    }

    receipt_id == receipt_id(project, context.item, decision) and entry["address"] == request_address(context) and
      valid_payload?(context, intent) and same_original_receipt?(context, intent) and
      (entry["receipt"] == nil or valid_payload?(context, entry["receipt"]))
  end

  defp valid_intent?(_entry, _item, _decision), do: false

  defp valid_progress?(%{"completed" => completed, "conflict" => conflict} = entry)
       when is_list(completed) and is_boolean(conflict) do
    completed == Enum.take(@steps, length(completed)) and
      valid_pending?(entry["pending"], Enum.at(@steps, length(completed))) and
      valid_confirmation?(entry["confirmed"], completed) and
      (entry["reason"] == nil or is_binary(entry["reason"]))
  end

  defp valid_progress?(_entry), do: false

  defp valid_confirmation?(nil, []), do: true
  defp valid_confirmation?(image, [_ | _]), do: valid_image?(image)
  defp valid_confirmation?(_image, _completed), do: false

  defp valid_pending?(nil, _step), do: true

  defp valid_pending?(%{"step" => step, "before" => before, "after" => expected}, step) when step in @steps do
    valid_image?(before) and valid_image?(expected) and expected_preimage?(step, before, expected)
  end

  defp valid_pending?(_pending, _step), do: false

  defp expected_preimage?("receipt", before, expected), do: before == expected

  defp expected_preimage?("labels", before, expected),
    do: expected == %{before | "labels" => Enum.reject(before["labels"], &decision_label?/1)}

  defp expected_preimage?("workpad", before, expected), do: expected == %{before | "workpad_digest" => expected["workpad_digest"]}

  defp expected_preimage?("queue", before, %{"state" => %{"name" => "Todo", "type" => "unstarted"}} = expected),
    do: expected == %{before | "state" => expected["state"]}

  defp expected_preimage?("queue", _before, _expected), do: false

  defp valid_image?(%{"labels" => labels, "state" => state} = image) when is_list(labels) and is_map(state) do
    Enum.all?(~w(id name type), &is_binary(state[&1])) and
      Enum.all?(~w(issue_revision workpad_id workpad_revision), &is_binary(image[&1])) and
      Enum.all?(~w(workpad_digest guards comments), &valid_digest?(image[&1])) and
      Enum.all?(labels, &match?(%{"id" => id, "name" => name} when is_binary(id) and is_binary(name), &1))
  end

  defp valid_image?(_image), do: false

  defp uuid(identity) do
    <<a::32, b::16, c::12, _::4, d::14, _::2, e::48, _::binary>> = :crypto.hash(:sha256, :erlang.term_to_binary(identity, [:deterministic]))
    bytes = <<a::32, b::16, 4::4, c::12, 2::2, d::14, e::48>> |> Base.encode16(case: :lower)
    Enum.map_join([{0, 8}, {8, 4}, {12, 4}, {16, 4}, {20, 12}], "-", fn {start, size} -> String.slice(bytes, start, size) end)
  end

  defp valid_uuid?(id), do: is_binary(id) and Regex.match?(~r/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/, id)
  defp valid_digest?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)
  defp digest(value), do: OperatorScope.digest(value)
end
