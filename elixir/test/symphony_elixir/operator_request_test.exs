defmodule SymphonyElixir.OperatorRequestTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{OperatorRequest, OperatorState}

  @binding %{
    "project_id" => "profile",
    "issue_id" => "target-issue",
    "identifier" => "ENG-1",
    "workspace" => "/workspace/eng-1",
    "workflow_id" => "workflow",
    "definition_id" => "definition",
    "attempt_id" => "original",
    "port_id" => "port",
    "thread_id" => "root",
    "turn_id" => "turn"
  }
  @call %{"call_id" => "item", "rpc_id" => 24, "turn_id" => "turn"}
  @written %{"kind" => "written", "occurrence_id" => "occurrence", "question" => "What should the worker do?"}
  @numbered Map.merge(@written, %{
              "kind" => "numbered",
              "options" => [
                %{"number" => 1, "label" => "Proceed", "description" => "Use the agreed plan."},
                %{"number" => 2, "label" => "Review", "description" => "Wait for the team's review."}
              ],
              "recommendation" => 2
            })

  @id @binding["issue_id"]

  setup do
    directory = Path.join(System.tmp_dir!(), "symphony-request-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(directory) end)
    %{path: Path.join(directory, "operator-state.json")}
  end

  test "one live numbered reply persists before exact root acknowledgement", %{path: path} do
    assert {:ok, operator, request} = OperatorRequest.open(OperatorState.default(), @binding, @numbered, @call)
    assert {:ok, ^operator, ^request} = OperatorRequest.open(operator, @binding, @numbered, @call)
    operator = reload(path, operator)
    refute OperatorRequest.dispatchable?(operator, @id)
    assert OperatorRequest.dispatchable?(operator, "unrelated")
    refute operator.paused
    view = operator |> OperatorRequest.view() |> Map.fetch!(@id)
    assert %{status: :open, delivery: :live, recommended: "2", receipt: nil, answer_allowed: true} = view
    refute inspect(view) =~ request["handle"]

    assert {:error, :invalid_owner_choice} = OperatorRequest.submit(operator, reply(view, 3), :browser)
    assert {:ok, operator, %{"receipt" => receipt}} = OperatorRequest.submit(operator, reply(view, 2), :telegram)
    assert %{"answer" => "2", "source" => "telegram"} = receipt
    operator = reload(path, operator)
    assert {:ok, ^operator, %{"receipt" => ^receipt}} = OperatorRequest.submit(operator, reply(view, "1"), :browser)
    assert %{status: :answer_saved, delivery: :live} = OperatorRequest.view(operator)[@id]
    refute OperatorRequest.dispatchable?(operator, @id)

    assert {:error, :owner_receipt_unavailable} =
             OperatorRequest.ack(operator, Map.put(@binding, "thread_id", "child"), request["handle"], receipt["id"])

    assert {:error, :owner_receipt_unavailable} = OperatorRequest.ack(operator, @binding, request["handle"], "wrong")

    assert {:ok, operator, result} = OperatorRequest.ack(operator, @binding, request["handle"], receipt["id"])
    operator = reload(path, operator)
    assert %{status: :acknowledged, delivery: :acknowledged, acknowledged_at: timestamp} = OperatorRequest.view(operator)[@id]
    assert timestamp == result["acknowledged_at"]
    assert {:ok, ^operator, ^result} = OperatorRequest.ack(operator, @binding, request["handle"], receipt["id"])
    assert operator.holds == %{}
    assert OperatorRequest.dispatchable?(operator, @id)
    false_receipt = put_in(operator.owner_requests[@id]["receipt"], nil)
    assert {:error, :stale_owner_request} = OperatorRequest.submit(false_receipt, reply(view, 1), :browser)
    assert :ok = OperatorState.save(path, false_receipt)
    assert {:error, :invalid_operator_state} = OperatorState.load(path)

    next_call = %{@call | "call_id" => "follow-up-item", "rpc_id" => "rpc-25"}
    assert {:ok, next, _} = OperatorRequest.open(operator, @binding, @written, next_call)
    next = reload(path, next)
    previous_id = receipt["id"]
    assert %{status: :open, history: [%{status: :acknowledged, receipt: %{id: ^previous_id, answer: "2"}}]} = OperatorRequest.view(next)[@id]
    assert {:ok, ^next, ^result} = OperatorRequest.ack(next, @binding, request["handle"], previous_id)
    assert {:ok, ^next, %{"receipt" => ^receipt}} = OperatorRequest.read(next, @binding, request["handle"])
    assert :ok = OperatorState.save(path, put_in(next.owner_requests[@id]["history"], [false]))
    assert {:error, :invalid_operator_state} = OperatorState.load(path)
    refute OperatorRequest.dispatchable?(next, @id)
  end

  test "a lost written request keeps its receipt and spends a successor authorization", %{path: path} do
    assert {:ok, operator, _} = OperatorRequest.open(OperatorState.default(), @binding, @written, @call)
    original = OperatorRequest.view(operator)[@id]
    assert {:ok, operator, _} = OperatorRequest.hold(reload(path, operator), @id, "Worker reached its timeout")
    held = OperatorRequest.view(operator)[@id]
    refute original.hold_id == held.hold_id
    assert %{status: :held, delivery: :held, queue_allowed: false, answer_allowed: true} = held
    assert {:error, :stale_owner_request} = OperatorRequest.submit(operator, reply(original, "Old page"), :browser)
    assert {:error, :owner_reply_required} = OperatorRequest.queue(operator, queue(held), @binding)
    assert {:error, :owner_reply_pending} = OperatorRequest.consume(operator, successor("unauthorized"))

    for invalid <- ["  ", <<255>>, String.duplicate("é", 4_001)] do
      assert {:error, :invalid_owner_reply} = OperatorRequest.submit(operator, reply(held, invalid), :telegram)
    end

    answer = String.duplicate("é", 4_000)
    assert {:ok, operator, %{"receipt" => receipt}} = OperatorRequest.submit(operator, reply(held, answer), :browser)
    assert %{"answer" => ^answer, "source" => "browser"} = receipt
    assert {:ok, ^operator, %{"receipt" => ^receipt}} = OperatorRequest.submit(operator, reply(held, "competing"), :telegram)

    assert {:error, :stale_owner_hold} =
             OperatorRequest.queue(operator, queue(held), Map.put(@binding, "workspace", "/other"))

    assert {:ok, operator, _} = OperatorRequest.queue(operator, queue(held), @binding)
    operator = reload(path, operator)
    assert {:ok, ^operator, _} = OperatorRequest.queue(operator, queue(held), @binding)
    assert {:ok, ^operator, _} = OperatorRequest.hold(operator, @id, "Runtime restarted")
    assert %{status: :queued} = OperatorRequest.view(operator)[@id]
    assert OperatorRequest.dispatchable?(operator, @id)
    first = successor("first")
    assert {:ok, operator, first_handle} = OperatorRequest.consume(operator, first)
    assert %{status: :answer_saved, delivery: :successor, attempt_id: "first"} = OperatorRequest.view(operator)[@id]
    refute OperatorRequest.dispatchable?(operator, @id)
    assert {:error, :owner_reply_pending} = OperatorRequest.consume(operator, successor("unauthorized"))
    assert {:error, :owner_receipt_unavailable} = OperatorRequest.read(operator, first, first_handle)

    assert {:ok, operator, _} = OperatorRequest.bind(operator, first)
    assert {:error, :owner_request_binding_changed} = OperatorRequest.bind(operator, Map.put(first, "port_id", "mismatch"))
    assert {:error, :owner_receipt_unavailable} = OperatorRequest.ack(operator, first, first_handle, receipt["id"])
    assert {:error, :owner_receipt_unavailable} = OperatorRequest.read(operator, @binding, first_handle)
    assert {:error, :owner_receipt_unavailable} = OperatorRequest.read(operator, first, "different")
    assert {:ok, operator, %{"handle" => ^first_handle, "receipt" => ^receipt}} = OperatorRequest.read(operator, first, first_handle)
    assert {:ok, operator, _} = OperatorRequest.hold(reload(path, operator), @id)
    assert {:error, :owner_receipt_unavailable} = OperatorRequest.ack(operator, first, first_handle, receipt["id"])
    refute OperatorRequest.dispatchable?(operator, @id)
    assert {:error, :stale_owner_hold} = OperatorRequest.queue(operator, queue(held), @binding)
    new_hold = OperatorRequest.view(operator)[@id]
    refute held.hold_id == new_hold.hold_id
    assert %{receipt: %{answer: ^answer}, queue_allowed: true, answer_allowed: false} = new_hold
    assert new_hold.attempt_id == "first"

    assert {:ok, operator, _} = OperatorRequest.queue(operator, queue(new_hold), @binding)
    second = successor("second")
    assert {:ok, operator, second_handle} = OperatorRequest.consume(operator, second)
    refute first_handle == second_handle
    assert {:ok, operator, _} = OperatorRequest.bind(operator, second)
    assert {:ok, operator, %{"receipt" => ^receipt}} = OperatorRequest.read(operator, second, second_handle)
    assert {:ok, operator, _} = OperatorRequest.ack(operator, second, second_handle, receipt["id"])
    assert OperatorRequest.dispatchable?(reload(path, operator), @id)
  end

  test "stale queued authorization is revoked without spending the saved reply", %{path: path} do
    assert {:ok, operator, _} = OperatorRequest.open(OperatorState.default(), @binding, @written, @call)
    assert {:ok, operator, _} = OperatorRequest.hold(operator, @id)
    held = OperatorRequest.view(operator)[@id]
    assert {:ok, operator, _} = OperatorRequest.submit(operator, reply(held, "Keep the saved reply"), :browser)
    assert {:ok, operator, _} = OperatorRequest.queue(operator, queue(held), @binding)
    mismatched = Map.put(successor("new"), "definition_id", "changed")
    assert {:error, :stale_owner_hold} = OperatorRequest.consume(operator, mismatched)
    assert {:ok, operator, _} = OperatorRequest.revoke_queue(operator, @id, "The workflow changed")
    assert {:ok, ^operator, _} = OperatorRequest.revoke_queue(operator, @id, "Already held")
    operator = reload(path, operator)
    assert %{status: :answer_saved, queue_allowed: true, detail: "The workflow changed"} = OperatorRequest.view(operator)[@id]
    assert {:error, :stale_owner_hold} = OperatorRequest.queue(operator, queue(held), @binding)
    assert {:error, :owner_reply_pending} = OperatorRequest.consume(operator, successor("new"))
  end

  test "an independently replaced owner hold makes old controls stale and stored state invalid", %{path: path} do
    assert {:ok, operator, _} = OperatorRequest.open(OperatorState.default(), @binding, @written, @call)
    view = OperatorRequest.view(operator)[@id]
    altered = put_in(operator.holds[@id]["hold_id"], "different-hold")
    assert {:error, :request_hold_changed} = OperatorRequest.submit(altered, reply(view, "Answer"), :browser)
    assert {:error, :request_hold_changed} = OperatorRequest.hold(altered, @id)
    assert {:error, :stale_owner_hold} = OperatorRequest.queue(altered, queue(view), @binding)
    assert :ok = OperatorState.save(path, altered)
    assert {:error, :invalid_operator_state} = OperatorState.load(path)
  end

  test "saved requests reject unknown purposes and verification purposes on written questions", %{path: path} do
    default = OperatorState.default()
    assert {:ok, numbered, _} = OperatorRequest.open(default, @binding, @numbered, @call, :automatic_verification)
    reload(path, numbered)

    assert {:ok, written, _} = OperatorRequest.open(default, @binding, @written, @call)
    reload(path, written)

    unknown_purpose = put_in(numbered.owner_requests[@id]["purpose"], "unknown")
    malformed_verification = put_in(written.owner_requests[@id]["purpose"], "automatic_verification")

    for invalid <- [unknown_purpose, malformed_verification] do
      assert :ok = OperatorState.save(path, invalid)
      assert {:error, :invalid_operator_state} = OperatorState.load(path)
    end
  end

  test "unsupported request schema, invalid payloads and unrelated holds fail closed", %{path: path} do
    operator = OperatorState.default()
    assert {:ok, ^operator, nil} = OperatorRequest.bind(operator, @binding)
    assert {:ok, ^operator, nil} = OperatorRequest.consume(operator, @binding)
    assert {:ok, ^operator, nil} = OperatorRequest.hold(operator, @id)
    refute OperatorRequest.unresolved?(operator, @id)
    assert {:error, :owner_receipt_unavailable} = OperatorRequest.read(operator, @binding, "unknown")

    assert {:error, :invalid_owner_request} = OperatorRequest.open(operator, @binding, @written, %{})
    assert {:error, :invalid_owner_request} = OperatorRequest.open(operator, nil, @written, @call)
    assert {:error, :invalid_owner_request} = OperatorRequest.open(operator, @binding, %{"kind" => "approval"}, @call)

    for args <- [
          %{@written | "question" => " "},
          Map.put(@written, "options", ["yes"]),
          Map.delete(@numbered, "options"),
          Map.put(@numbered, "recommendation", 3)
        ] do
      assert {:error, :invalid_owner_request} = OperatorRequest.open(operator, @binding, args, @call)
    end

    blocked = put_in(operator.holds[@id], %{"reason" => "Paused by operator", "identifier" => "ENG-1"})
    assert {:error, :issue_held} = OperatorRequest.open(blocked, @binding, @written, @call)
    assert {:ok, operator, _} = OperatorRequest.open(operator, @binding, @written, @call)
    assert OperatorRequest.unresolved?(operator, @id)
    assert {:error, :owner_request_already_open} = OperatorRequest.open(operator, @binding, @numbered, @call)
    assert {:error, :invalid_owner_reply} = OperatorRequest.submit(operator, %{}, :telegram)
    assert {:error, :stale_owner_request} = OperatorRequest.submit(operator, %{"address" => nil, "answer" => "Answer"}, :telegram)
    assert {:error, :stale_owner_hold} = OperatorRequest.queue(operator, %{}, @binding)
    assert {:error, :stale_owner_hold} = OperatorRequest.queue(operator, queue(OperatorRequest.view(operator)[@id]), @binding)
    assert {:error, :owner_receipt_unavailable} = OperatorRequest.read(operator, @binding, nil)
    assert {:error, :owner_receipt_unavailable} = OperatorRequest.ack(operator, @binding, "handle", 1234)
    assert {:ok, ^operator, nil} = OperatorRequest.bind(operator, @binding)

    false_request = Map.put(operator, :owner_requests, %{@id => %{"phase" => "forged"}})
    assert :ok = OperatorState.save(path, false_request)
    assert {:error, :invalid_operator_state} = OperatorState.load(path)
    assert :ok = OperatorState.save(path, Map.put(operator, :owner_requests, %{@id => false}))
    assert {:error, :invalid_operator_state} = OperatorState.load(path)
    assert :ok = OperatorState.save(path, Map.put(operator, :owner_requests, false))
    assert {:error, :invalid_operator_state} = OperatorState.load(path)
    assert :ok = OperatorState.save(path, Map.delete(operator, :owner_requests))
    assert {:error, :invalid_operator_state} = OperatorState.load(path)
  end

  test "an oversized state write preserves the last private checkpoint", %{path: path} do
    operator = reload(path, OperatorState.default())
    oversized = %{operator | instructions: %{"one" => String.duplicate("x", 2_097_152)}}
    assert {:error, :operator_state_too_large} = OperatorState.save(path, oversized)
    assert {:ok, ^operator} = OperatorState.load(path)
  end

  test "settled history is bounded by count and an active lease keeps its original record" do
    completed = ["receipt", "labels", "workpad", "queue"]
    origin = ~U[2026-11-19 00:00:00Z]

    operations =
      Map.new(1..70, fn rank ->
        time = origin |> DateTime.add(rank, :second) |> DateTime.to_iso8601()
        {"op-#{rank}", %{"pending" => nil, "completed" => completed, "receipt" => %{"recorded_at" => time}}}
      end)

    unresolved = %{"pending" => %{"step" => "workpad"}, "completed" => ["receipt"], "receipt" => %{"recorded_at" => DateTime.to_iso8601(origin)}}
    operator = Map.put(OperatorState.default(), :decision_operations, Map.put(operations, "unresolved", unresolved))
    compacted = OperatorState.compact(operator, %{operations: MapSet.new(["op-1"]), issues: MapSet.new()})

    assert map_size(compacted.decision_operations) == 66
    assert compacted.decision_operations["op-70"] == operations["op-70"]
    assert compacted.decision_operations["op-1"] == operations["op-1"]
    assert compacted.decision_operations["unresolved"] == unresolved
    refute Map.has_key?(compacted.decision_operations, "op-2")
  end

  defp reply(view, answer), do: %{"address" => view.address, "answer" => answer}
  defp queue(view), do: %{"address" => view.address, "hold_id" => view.hold_id}

  defp successor(id) do
    Map.merge(@binding, %{"attempt_id" => id, "port_id" => "port-#{id}", "thread_id" => "thread-#{id}"})
  end

  defp reload(path, state) do
    assert :ok = OperatorState.save(path, state)
    assert {:ok, ^state} = OperatorState.load(path)
    state
  end
end
