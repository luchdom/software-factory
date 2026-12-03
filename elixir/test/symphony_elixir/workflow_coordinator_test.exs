defmodule SymphonyElixir.WorkflowCoordinatorTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{OperatorState, Orchestrator, WorkflowCoordinator}
  alias SymphonyElixir.Tracker.Issue

  defp issue(id, priority, extra \\ []) do
    row = %Issue{id: id, identifier: id, title: id, priority: priority, state: "Todo", state_type: "unstarted"}
    struct!(%{row | dependencies_complete: true, dispatchable: true}, extra)
  end

  defp select(items, state \\ %Orchestrator.State{operator: OperatorState.default()}) do
    WorkflowCoordinator.select(items, state, "scope", %{"todo" => "Todo"}, &Issue.routable?(&1, []))
  end

  test "only an explicit native profile uses coordinated intake" do
    assert WorkflowCoordinator.enabled?(%{"intake_owner" => "symphony", "coordinator_enabled" => true})
    refute WorkflowCoordinator.enabled?(%{"intake_owner" => "external", "coordinator_enabled" => true})
    assert WorkflowCoordinator.ordered([nil, issue("ENG-1", 2)]) == [issue("ENG-1", 2), nil]
    assert select([]) == :empty
  end

  test "a confirmed owner answer resumes only its own issue once it is the only active assignment" do
    saved = issue("ENG-9", 4, state: "In Progress", state_type: "started")
    other = issue("ENG-1", 1)
    id = saved.id
    hold = %{"reason" => "awaiting_owner_reply", "identifier" => id, "hold_id" => "hold", "owner_request_id" => "ask"}
    request = %{"phase" => "queued", "receipt" => %{}, "source" => %{"issue_id" => id}, "hold_id" => "hold", "question" => %{"id" => "ask"}}
    operator = Map.merge(OperatorState.default(), %{holds: %{id => hold}, owner_requests: %{id => request}})
    state = %Orchestrator.State{operator: operator}
    assert {:ready, ^saved} = select([other, saved], state)
    assert {:busy, _} = select([%{other | state: "In Progress", state_type: "started"}, saved], state)
    assert {:busy, ^id} = select([other, saved], put_in(state.operator.owner_requests[id]["hold_id"], "stale"))
    finished = %{operator | holds: %{id => %{"reason" => "awaiting_review", "review_state" => saved.state}}, owner_requests: %{}}
    assert :empty = select([], %Orchestrator.State{operator: finished})
  end

  test "order is independent of tracker order and excludes blocked or incomplete candidates" do
    a = issue("ENG-2", 2, created_at: ~U[2026-11-01 11:00:00Z])
    b = issue("ENG-1", 2, created_at: a.created_at)
    c = issue("ENG-3", 2, created_at: ~U[2026-11-01 12:00:00Z])
    unavailable = [issue("ENG-4", 1, dispatchable: false), issue("ENG-5", 1, dependencies_complete: false)]
    unprioritized = issue("ENG-0", 0, created_at: ~U[2024-01-01 12:00:00Z])
    items = [a, b, c, unprioritized, issue("ENG-6", 2)] ++ unavailable

    for rows <- [items, Enum.reverse(items), Enum.drop(items, 2) ++ [a, b]] do
      assert {:ready, ^b} = select(rows)
    end
  end

  test "a started issue in any board column, a retry or an interrupted reservation owns the slot" do
    ready = issue("ENG-1", 1)
    other = issue("ENG-99", 4, state: "Waiting on supplier", state_type: "started")
    state = %Orchestrator.State{operator: OperatorState.default()}
    assert {:busy, "ENG-99"} = select([ready, other], state)

    for changed <- [%{state | retry_attempts: %{"ENG-99" => %{}}}, %{state | blocked: %{"ENG-99" => %{}}}, %{state | running: %{"ENG-99" => %{}}}, %{state | claimed: MapSet.new(["ENG-99"])}] do
      assert {:busy, "ENG-99"} = select([ready], changed)
    end

    for hold <- [
          %{"reason" => "awaiting_review", "recovered" => true},
          %{"reason" => "awaiting_review"},
          %{"reason" => "awaiting_review", "review_state" => nil},
          %{"reason" => "Stopped by operator"},
          %{"reason" => "awaiting_owner_reply"}
        ] do
      state = put_in(state.operator.holds["ENG-99"], Map.put(hold, "identifier", "ENG-99"))
      assert {:busy, "ENG-99"} = select([ready], state)
    end

    state = put_in(state.operator.holds["ENG-99"], %{"reason" => "awaiting_review", "identifier" => "ENG-99", "review_state" => other.state})
    assert {:busy, "ENG-99"} = select([other, ready], state)
    assert {:busy, "ENG-99"} = select([other, ready], %{state | claimed: MapSet.new([other.id])})
    assert {:busy, "ENG-99"} = select([%{other | state: "In Progress"}, ready], state)
  end

  test "the same rules rank Backlog and Todo and respect owner hold labels" do
    recent = %{"id" => "a", "identifier" => "ENG-1", "priority" => 2, "createdAt" => "2026-04-02T00:00:00Z"}
    first = %{recent | "id" => "b", "identifier" => "ENG-2", "createdAt" => "2026-04-01T00:00:00Z"}
    unknown = %{recent | "createdAt" => nil}
    assert WorkflowCoordinator.first_linear([unknown, recent, first]) == first
    assert WorkflowCoordinator.first_linear([]) == nil
    assert select([issue("ENG-1", 1, labels: ["Needs-Decision"])]) == :empty
    state = %Orchestrator.State{operator: OperatorState.default()}
    released = put_in(state.operator.holds["ENG-1"], %{"identifier" => "ENG-1", "reason" => "delivered"})
    assert {:ready, %{identifier: "ENG-2"}} = select([issue("ENG-2", 2)], released)
    blocked = %{"reason" => "awaiting_review", "delivery" => %{"phase" => "blocked"}}
    local = put_in(state.operator.holds["ENG-9"], blocked)
    assert {:busy, "ENG-9"} = select([issue("ENG-9", 1, state: "Done", state_type: "completed")], local)
    assert {:busy, "ENG-1"} = select([issue("ENG-1", 1, state: "In Progress", state_type: "started")], released)
  end

  test "an explicit requeue resumes its one registered issue and releases a confirmed terminal issue" do
    updated = ~U[2026-04-01 00:00:00Z]
    active = issue("ENG-9", 4, state: "In Progress", state_type: "started", updated_at: updated)
    newer = issue("ENG-1", 1)
    state = %Orchestrator.State{operator: OperatorState.default()}
    marker = %{"identifier" => active.identifier, "reason" => "resume_queued", "state" => active.state, "revision" => DateTime.to_iso8601(updated)}
    state = put_in(state.operator.holds[active.id], marker)
    assert WorkflowCoordinator.authorized_resume?(state.operator, "scope", active.id)
    assert {:ready, ^active} = select([active, newer], state)
    assert {:busy, "ENG-9"} = select([%{active | labels: ["operator-hold"]}, newer], state)
    assert {:busy, "ENG-9"} = select([%{active | updated_at: DateTime.add(updated, 1)}, newer], state)
    assert {:busy, "ENG-9"} = select([%{active | state: "Todo"}, newer], state)
    invalid_revision = put_in(state.operator.holds[active.id]["revision"], "invalid")
    assert {:busy, "ENG-9"} = select([active, newer], invalid_revision)
    assert {:ready, ^newer} = select([%{active | state_type: "canceled", state: "Canceled"}, newer], state)
  end

  test "a legacy review only releases the queue when Linear confirms the issue is terminal" do
    old = issue("ENG-99", 1)
    ready = issue("ENG-1", 2)
    state = %Orchestrator.State{operator: OperatorState.default()}
    state = put_in(state.operator.holds[old.id], %{"reason" => "awaiting_review", "identifier" => old.identifier})

    assert {:busy, "ENG-99"} = select([old, ready], state)
    assert {:busy, "ENG-99"} = select([ready], state)
    assert {:ready, ^ready} = select([%{old | state: "Shipped", state_type: "completed"}, ready], state)
    assert {:ready, ^ready} = select([%{old | state: "Won't do", state_type: "canceled"}, ready], state)
  end
end
