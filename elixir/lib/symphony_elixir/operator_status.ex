defmodule SymphonyElixir.OperatorStatus do
  @moduledoc false

  alias SymphonyElixir.{HttpServer, OperatorBoard, OperatorDecision, OperatorOperations, OperatorScope}
  alias SymphonyElixir.{OperatorTelegram, OperatorVerification, Orchestrator, ProjectMetrics}

  @spec snapshot(map(), GenServer.server()) :: {:ok, map()} | {:error, atom()}
  def snapshot(filters, orchestrator) do
    with {:ok, scope} <- OperatorOperations.scope(),
         {:ok, filter} <- filter(filters),
         {:ok, status} <- filtered_status(scope, filter, orchestrator),
         {:ok, ^scope} <- OperatorOperations.scope() do
      {:ok, status}
    end
  end

  defp filtered_status(scope, {:operation, id}, orchestrator) do
    case OperatorOperations.get(id, orchestrator) do
      {:ok, operation} -> {:ok, Map.put(identity(scope), :operation, operation)}
      error -> error
    end
  end

  defp filtered_status(scope, {:issue, id}, orchestrator), do: runtime_status(scope, orchestrator, id)
  defp filtered_status(scope, :all, orchestrator), do: runtime_status(scope, orchestrator, nil)

  defp filter(filters) when map_size(filters) == 0, do: {:ok, :all}
  defp filter(%{"issue_id" => id} = filters) when map_size(filters) == 1, do: validate_filter(:issue, id)
  defp filter(%{"operation_id" => id} = filters) when map_size(filters) == 1, do: validate_filter(:operation, id)
  defp filter(_filters), do: {:error, :invalid_request}

  defp validate_filter(key, id) do
    if public_id(id), do: {:ok, {key, id}}, else: {:error, :invalid_request}
  end

  defp runtime_status(scope, orchestrator, issue_id) do
    case Orchestrator.scoped_snapshot(orchestrator, 5_000, scope.id) do
      %{operator: operator, running: running} = snapshot ->
        board = OperatorBoard.snapshot_for(scope.id)
        items = Enum.filter(board.issues, &matches?(public_id(&1.id), issue_id))
        runs = Enum.filter(running, &matches?(public_id(&1.issue_id), issue_id))
        requests = current_requests(orchestrator, issue_id, scope.id)
        legacy = legacy_receipts(issue_id, orchestrator, scope.id)
        holds = visible_holds(scope, operator.holds, legacy, issue_id)

        if issue_id && Enum.all?([items, runs, holds, requests, legacy], &(&1 == [])) do
          {:error, :not_found}
        else
          {:ok,
           Map.merge(identity(scope), %{
             enabled_operations: if(snapshot[:intake_owner] == "external", do: [], else: enabled_actions(scope)),
             intake: %{paused: operator.paused, available: operator.error == nil},
             ready_to_release: snapshot[:ready_to_release] == true and board[:verifying] == false,
             release_blocker: release_blocker(snapshot, board, items),
             issues: Enum.map(items, &public_issue/1),
             running: Enum.map(runs, &public_run/1),
             holds: Enum.map(holds, &public_hold/1),
             requests: requests ++ Enum.flat_map(items, &legacy_open_request/1),
             owner_receipts: legacy,
             verification: Enum.map(items, &verification(&1, board, issue_id != nil, scope.id)),
             telegram: pairing(scope.id),
             metrics: ProjectMetrics.health()
           })}
        end

      _ ->
        {:error, :unavailable}
    end
  end

  defp release_blocker(snapshot, board, items) do
    activity = [
      drain_activity(board[:verifying_issue], "Running host verification"),
      snapshot[:release_activity],
      drain_activity(List.first(snapshot[:retrying] || []), "Waiting for retry"),
      drain_activity(List.first(snapshot[:blocked] || []), "Blocked")
    ]

    case Enum.find(activity, &is_map/1) do
      %{issue_id: id, phase: phase} ->
        item = Enum.find(items, &(&1.id == id))
        %{issue: item && public_id(item.identifier), phase: phase}

      nil ->
        nil
    end
  end

  defp drain_activity(nil, _phase), do: nil
  defp drain_activity(%{issue_id: id}, phase), do: drain_activity(id, phase)
  defp drain_activity(id, phase), do: %{issue_id: id, phase: phase}

  defp identity(scope) do
    %{
      scope: scope.id,
      profile_id: public_id(scope.profile_id),
      runtime: %{kind: scope.kind, tracker: "linear", tracker_project: public_id(scope.tracker_project)}
    }
  end

  defp enabled_actions(scope) do
    OperatorOperations.actions()
    |> Enum.reject(fn
      "requeue_hold" -> scope.kind == :raw
      "verify" -> not OperatorVerification.available?()
      _ -> false
    end)
    |> Enum.sort()
  end

  defp matches?(nil, _selected), do: false
  defp matches?(id, selected), do: selected == nil or selected == id

  defp public_issue(item) do
    %{issue_id: public_id(item.id), identifier: public_id(item.identifier), revision: public_id(item.revision)}
  end

  defp public_run(run) do
    %{issue_id: public_id(run.issue_id), attempt_id: public_id(Map.get(run, :attempt_id)), started_at: run.started_at}
  end

  defp visible_holds(scope, holds, legacy, selected) do
    holds
    |> scoped_holds(scope, legacy)
    |> Enum.filter(fn {id, _hold} -> matches?(public_id(id), selected) end)
  end

  defp scoped_holds(holds, %{kind: :raw, id: scope}, legacy) do
    journals = MapSet.new(legacy, &{&1.issue_id, &1.operation_id})

    Enum.filter(holds, fn {id, hold} ->
      hold["scope"] == scope or MapSet.member?(journals, {id, hold["decision_operation_id"]})
    end)
  end

  defp scoped_holds(holds, %{kind: :profile}, _legacy), do: holds

  defp public_hold({id, hold}) do
    %{
      issue_id: public_id(id),
      identifier: public_id(hold["identifier"]),
      hold_id: public_id(OperatorBoard.review_token(hold) || hold["hold_id"]),
      kind: hold_kind(hold["reason"])
    }
  end

  defp hold_kind("Stopped by operator"), do: :stopped
  defp hold_kind("awaiting_review"), do: :awaiting_review
  defp hold_kind("owner_request"), do: :owner_request
  defp hold_kind("awaiting_owner_reply"), do: :owner_request
  defp hold_kind(_reason), do: :held

  defp current_requests(orchestrator, issue_id, scope_id) do
    case Orchestrator.operator_control(orchestrator, :request_list, %{"expected_scope" => scope_id}) do
      {:ok, %{scope_id: ^scope_id, requests: requests}} when is_map(requests) ->
        for {id, request} <- requests, matches?(public_id(id), issue_id) do
          %{
            issue_id: public_id(id),
            request_id: public_id(request[:request_id]),
            revision: public_id(request[:revision]) || safe_revision(request[:revision]),
            attempt_id: public_id(request[:attempt_id]),
            hold_id: public_id(request[:hold_id]),
            kind: request[:kind],
            status: request[:status],
            receipt_saved: is_map(request[:receipt]),
            queue_allowed: request[:queue_allowed] == true
          }
        end

      _ ->
        []
    end
  end

  defp safe_revision(revision) when is_integer(revision) and revision >= 0, do: revision
  defp safe_revision(_revision), do: nil

  defp legacy_open_request(%{id: id, decision: %{id: request}, workpad_updated_at: revision}) do
    [
      %{
        issue_id: public_id(id),
        request_id: public_id(request),
        revision: public_id(revision),
        kind: :legacy,
        status: :open
      }
    ]
  end

  defp legacy_open_request(_item), do: []

  defp legacy_receipts(issue_id, orchestrator, scope_id) do
    case OperatorDecision.operations(orchestrator: orchestrator, expected_scope: scope_id) do
      {:ok, views} ->
        for view <- views, matches?(public_id(view[:issue_id]), issue_id) do
          %{
            issue_id: public_id(view[:issue_id]),
            operation_id: public_id(view[:operation_id]),
            request_id: public_id(view[:request_id]),
            revision: public_id(view[:revision]),
            kind: :legacy,
            status: view[:status],
            receipt_saved: is_map(view[:receipt]),
            workpad: view[:workpad],
            queue: view[:queue]
          }
        end

      _ ->
        []
    end
  end

  defp verification(item, board, check_current?, scope_id) do
    id = item.id
    running = Map.get(board, :verifying_issue)
    failed = Map.get(board, :verification_error)

    evidence =
      case {running, failed} do
        {^id, _} -> %{status: :pending}
        {_, ^id} -> %{status: :unavailable, code: Map.get(board, :verification_code)}
        _ -> verification_receipt(item, check_current?, scope_id)
      end

    fields = %{
      issue_id: public_id(id),
      required: item.host_receipt_required,
      code: nil,
      finished_at: nil,
      source_sha256: nil
    }

    Map.merge(fields, evidence)
  end

  defp verification_receipt(item, check_current?, scope_id) do
    receipt = if check_current?, do: OperatorVerification.bound_receipt(item), else: Map.get(item, :verification)

    case receipt do
      %{"scope" => ^scope_id, "status" => status} when status in ["passed", "failed", "stale", "interrupted"] ->
        %{status: status, finished_at: public_id(receipt["finished_at"]), source_sha256: public_id(receipt["source_sha256"])}

      _ ->
        %{status: :missing}
    end
  end

  defp pairing(scope_id) do
    telegram = OperatorTelegram.snapshot(OperatorTelegram, scope_id)

    %{
      status: telegram.status,
      connection_error: telegram.error != nil,
      last_test_status: get_in(telegram, [:last_test, :status])
    }
  end

  defp public_id(id) do
    if OperatorScope.public_id?(id) and is_nil(HttpServer.operator_api_role(id)), do: id
  end
end
