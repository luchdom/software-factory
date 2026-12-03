defmodule SymphonyElixir.OperatorStatusCoverageTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{OperatorBoard, OperatorOperations, OperatorScope, OperatorStatus}

  defmodule Runtime do
    use GenServer

    def start_link(state), do: GenServer.start_link(__MODULE__, state, name: __MODULE__)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(:snapshot, _from, state), do: {:reply, state.snapshot, state}
    def handle_call({:operator_control, :request_list, _params}, _from, state), do: {:reply, state.requests, state}
    def handle_call({:operator_control, :decision_operation_get, _params}, _from, state), do: {:reply, {:error, :not_found}, state}
    def handle_call({:operator_control, :decision_operation_list, _params}, _from, state), do: {:reply, {:error, :unavailable}, state}
  end

  setup do
    root = Path.join(Path.dirname(Workflow.workflow_file_path()), "operator-status")
    File.mkdir_p!(root)

    write_workflow_file!(Workflow.workflow_file_path(),
      workspace_root: root,
      tracker_endpoint: "http://127.0.0.1:9/graphql",
      tracker_project_slug: "status-fixture",
      server_host: "127.0.0.1",
      server_port: 0
    )

    previous_read = System.get_env("SYMPHONY_OPERATOR_READ_TOKEN")
    previous_write = System.get_env("SYMPHONY_OPERATOR_WRITE_TOKEN")

    on_exit(fn ->
      HttpServer.consume_operator_credentials()
      restore_env("SYMPHONY_OPERATOR_READ_TOKEN", previous_read)
      restore_env("SYMPHONY_OPERATOR_WRITE_TOKEN", previous_write)
    end)

    System.put_env("SYMPHONY_OPERATOR_READ_TOKEN", "status-secret-read")
    System.put_env("SYMPHONY_OPERATOR_WRITE_TOKEN", "status-secret-write")
    :ok = HttpServer.consume_operator_credentials()
    start_supervised!(OperatorOperations)
    %{scope_id: OperatorScope.observation_id()}
  end

  test "operator status projects exact running, hold, request and verification evidence", %{scope_id: scope_id} do
    first =
      item("issue-pending", "ENG-21")
      |> Map.merge(%{
        decision: %{id: "legacy-workpad"},
        workpad_updated_at: "2026-11-18T15:00:00Z",
        workpad: "private-workpad"
      })

    middle = item("issue-unavailable", "ENG-22")

    verified =
      item("issue-verified", "ENG-23")
      |> Map.put(:verification, %{
        "status" => "passed",
        "scope" => scope_id,
        "output" => "verification-private-stdout",
        "finished_at" => "2026-11-18T16:00:00Z",
        "source_sha256" => "checked-source"
      })

    board = start_supervised!({OperatorBoard, fetch: fn -> {:ok, [first, middle, verified]} end})
    wait_for_board(50)

    :sys.replace_state(board, fn state ->
      %{state | verification: %{issue_id: first.id, scope_id: scope_id}, verification_error: middle.id, verification_code: :source_changed}
    end)

    stamp = ~U[2026-11-18 16:00:00Z]
    start_status_runtime(stamp, scope_id)

    assert {:ok, status} = OperatorStatus.snapshot(%{}, Runtime)

    assert status.running == [%{issue_id: first.id, attempt_id: "current-attempt", started_at: stamp}]

    assert Map.new(status.holds, &{&1.issue_id, &1.kind}) == %{
             "issue-stopped" => :stopped,
             "issue-review" => :awaiting_review,
             "issue-owner" => :owner_request,
             "issue-wait" => :owner_request,
             "issue-other" => :held
           }

    assert Enum.any?(status.requests, &match?(%{request_id: "owner-1", revision: 2, receipt_saved: true}, &1))
    assert Enum.any?(status.requests, &match?(%{request_id: "owner-2", revision: nil, receipt_saved: false}, &1))
    assert Enum.any?(status.requests, &match?(%{request_id: "legacy-workpad", kind: :legacy, status: :open}, &1))
    assert Enum.any?(status.verification, &match?(%{issue_id: "issue-pending", status: :pending}, &1))
    assert Enum.any?(status.verification, &match?(%{issue_id: "issue-unavailable", status: :unavailable, code: :source_changed}, &1))
    assert Enum.any?(status.verification, &match?(%{issue_id: "issue-verified", status: "passed", source_sha256: "checked-source"}, &1))
    assert status.release_blocker == %{issue: "ENG-21", phase: "Running host verification"}
    refute "requeue_hold" in status.enabled_operations

    for private <- ["status-secret-read", "status-secret-write", "private-workpad", "private-answer", "verification-private-stdout"] do
      refute Jason.encode!(status) =~ private
    end

    assert {:ok, %{running: [_], holds: [], requests: requests}} = OperatorStatus.snapshot(%{"issue_id" => first.id}, Runtime)
    assert Enum.all?(requests, &(&1.issue_id == first.id))
    assert {:error, :not_found} = OperatorStatus.snapshot(%{"issue_id" => "foreign-issue"}, Runtime)

    :sys.replace_state(board, &%{&1 | verification: nil})

    :sys.replace_state(Runtime, fn state ->
      put_in(state.snapshot[:retrying], [%{issue_id: middle.id, scope_id: scope_id}])
    end)

    assert {:ok, %{release_blocker: %{issue: "ENG-22", phase: "Waiting for retry"}}} = OperatorStatus.snapshot(%{}, Runtime)
  end

  test "invalid requests and unavailable runtime inputs are safe at the status boundary", %{scope_id: scope_id} do
    assert {:error, :invalid_request} = OperatorStatus.snapshot(%{"issue_id" => "../outside"}, Runtime)
    assert {:error, :invalid_request} = OperatorStatus.snapshot(%{"issue_id" => "status-secret-read"}, Runtime)
    assert {:error, :unavailable} = OperatorStatus.snapshot(%{}, Runtime)

    snapshot = %{scope_id: scope_id, operator: %{holds: %{}, paused: false, error: nil}, running: []}
    start_supervised!({Runtime, %{snapshot: snapshot, requests: {:error, :unavailable}}})
    assert {:error, :not_found} = OperatorStatus.snapshot(%{"operation_id" => "missing-operation"}, Runtime)
    assert {:ok, %{issues: [], requests: [], owner_receipts: []}} = OperatorStatus.snapshot(%{}, Runtime)
  end

  defp start_status_runtime(stamp, scope_id) do
    running = [%{issue_id: "issue-pending", scope_id: scope_id, attempt_id: "current-attempt", started_at: stamp}]
    operator = %{paused: false, error: nil, holds: holds(scope_id)}

    requests = %{
      "issue-pending" => %{
        request_id: "owner-1",
        revision: 2,
        attempt_id: "current-attempt",
        kind: :numbered,
        status: :answer_saved,
        receipt: %{answer: "private-answer"}
      },
      "issue-wait" => %{request_id: "owner-2", kind: :written, status: :open},
      "status-secret-read" => %{request_id: "unreportable"}
    }

    snapshot = %{scope_id: scope_id, operator: operator, running: running}
    reply = {:ok, %{requests: requests, scope_id: scope_id}}
    start_supervised!({Runtime, %{snapshot: snapshot, requests: reply}})
  end

  defp holds(scope_id) do
    for {id, reason} <- [
          {"issue-stopped", "Stopped by operator"},
          {"issue-review", "awaiting_review"},
          {"issue-owner", "owner_request"},
          {"issue-wait", "awaiting_owner_reply"},
          {"issue-other", "other"}
        ],
        into: %{} do
      {id, %{"reason" => reason, "identifier" => "ENG-HOLD", "hold_id" => id, "scope" => scope_id, "held_at" => "2026-11-18T15:00:00Z"}}
    end
  end

  defp item(id, identifier), do: %{id: id, identifier: identifier, revision: "revision", host_receipt_required: true}

  defp wait_for_board(0), do: flunk("project board failed to load its fixture")

  defp wait_for_board(attempts) do
    if OperatorBoard.snapshot().updated_at do
      :ok
    else
      Process.sleep(10)
      wait_for_board(attempts - 1)
    end
  end
end
