defmodule SymphonyElixir.OperatorApiTest do
  use SymphonyElixir.TestSupport

  import Plug.Conn, only: [get_resp_header: 2, put_req_header: 3]

  alias SymphonyElixir.{OperatorBoard, OperatorDecision, OperatorOperations, OperatorScope, OperatorState}
  alias SymphonyElixirWeb.Endpoint

  @base "/api/operator/v1"
  @read "fixture-read-capability"
  @write "fixture-write-capability"

  defmodule FixtureTracker do
    def fetch_issues_by_states(states), do: {:ok, Enum.filter(issues(), &(&1.state in states))}
    def fetch_issues_by_ids(ids), do: {:ok, Enum.filter(issues(), &(&1.id in ids))}
    defp issues, do: Application.get_env(:symphony_elixir, :operator_fixture_issues, [])
  end

  test "manual coordinator requests bind to a versioned profile and require write access for pickup" do
    target = %{"project" => "wrong-profile", "board" => "wrong-board", "workflow" => "wrong-workflow"}

    assert {403, %{"error" => %{"code" => "wrong_scope"}}} =
             request(:get, "/coordinator/next?" <> URI.encode_query(target), @read)

    assert {403, %{"error" => %{"code" => "write_required"}}} = request(:post, "/coordinator/next", @read, target)
    assert {403, %{"error" => %{"code" => "wrong_scope"}}} = request(:post, "/coordinator/next", @write, target)
  end

  setup do
    root = Path.join(Path.dirname(Workflow.workflow_file_path()), "workspaces")
    File.mkdir_p!(root)
    config = [workspace_root: root, tracker_endpoint: "http://127.0.0.1:9/graphql", tracker_project_slug: "fixture-one"]
    write_workflow_file!(Workflow.workflow_file_path(), config)
    Application.put_env(:symphony_elixir, :server_port_override, 0)
    endpoint_config = Application.fetch_env!(:symphony_elixir, Endpoint)
    previous_read = System.get_env("SYMPHONY_OPERATOR_READ_TOKEN")
    previous_write = System.get_env("SYMPHONY_OPERATOR_WRITE_TOKEN")

    on_exit(fn ->
      HttpServer.consume_operator_credentials()
      restore_env("SYMPHONY_OPERATOR_READ_TOKEN", previous_read)
      restore_env("SYMPHONY_OPERATOR_WRITE_TOKEN", previous_write)
      Application.put_env(:symphony_elixir, Endpoint, endpoint_config)
    end)

    consume_fixture_credentials()

    assert System.get_env("SYMPHONY_OPERATOR_READ_TOKEN") == nil
    assert System.get_env("SYMPHONY_OPERATOR_WRITE_TOKEN") == nil

    name = Module.concat(__MODULE__, FixtureOrchestrator)
    path = OperatorState.path()
    start_supervised!({Orchestrator, name: name, operator_state_path: path})
    issue = fixture_issue()
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [issue]} end})
    eventually(fn -> OperatorBoard.snapshot().updated_at end)
    start_supervised!(OperatorOperations)
    start_supervised!({HttpServer, port: 0, host: "127.0.0.1", orchestrator: name})
    {:ok, scope} = OperatorScope.current()

    %{name: name, scope: scope, config: config, path: path, issue: issue}
  end

  test "disabled, malformed, non-loopback, and read-principal writes are blocked before dispatch", %{scope: scope, name: name} do
    params = operation(scope, "read-mutation", "pause")

    assert {401, %{"error" => %{"code" => "unauthorized"}}} = request(:get, "/status", nil)
    assert {401, %{"error" => %{"code" => "unauthorized"}}} = request(:get, "/status", "invalid")
    assert {403, %{"error" => %{"code" => "write_required"}}} = request(:post, "/operations", @read, params)
    assert {403, %{"error" => %{"code" => "loopback_required"}}} = request(:get, "/status", @read, nil, host: "elsewhere.example")
    assert {403, %{"error" => %{"code" => "loopback_required"}}} = request(:get, "/status", @read, nil, remote_ip: {192, 0, 2, 1})
    assert {400, %{"error" => %{"code" => "invalid_request"}}} = request(:post, "/operations", @write, "{malformed")
    assert {400, %{"error" => %{"code" => "invalid_request"}}} = request(:post, "/operations", @write, %{params | "action" => "answer_owner"})
    assert {400, %{"error" => %{"code" => "invalid_request"}}} = request(:post, "/operations", @write, %{params | "operation_id" => @write})
    assert {404, %{"error" => %{"code" => "not_found"}}} = request(:get, "/operations/read-mutation")
    refute Orchestrator.snapshot(name, 1_000).operator.paused

    endpoint = Application.fetch_env!(:symphony_elixir, Endpoint)
    assert :ok = Endpoint.config_change([{Endpoint, Keyword.put(endpoint, :operator_controls_enabled, false)}], [])
    assert {:error, :controls_disabled} = OperatorOperations.browser(:pause, %{}, name, scope.id)
    refute Orchestrator.snapshot(name, 1_000).operator.paused
    assert :ok = Endpoint.config_change([{Endpoint, endpoint}], [])

    System.put_env("SYMPHONY_OPERATOR_READ_TOKEN", @read)
    System.put_env("SYMPHONY_OPERATOR_WRITE_TOKEN", @read)
    assert :ok = HttpServer.consume_operator_credentials()
    assert {404, %{"error" => %{"code" => "operator_api_disabled"}}} = request(:get, "/status")
  end

  test "status and operation reads expose only scoped, redacted evidence", %{scope: scope, issue: issue} do
    assert {200, status} = request(:get, "/status")
    assert status["scope"] == scope.id
    assert status["runtime"] == %{"kind" => "raw", "tracker" => "linear", "tracker_project" => "fixture-one"}
    assert status["telegram"]["status"] in ["not connected", "unavailable"]
    assert status["metrics"]["health"] == "unavailable"
    assert status["issues"] == [%{"issue_id" => issue.id, "identifier" => issue.identifier, "revision" => issue.revision}]
    assert {404, %{"error" => %{"code" => "not_found"}}} = request(:get, "/status?issue_id=foreign-issue")
    assert {200, %{"issues" => [_], "verification" => [%{"status" => "missing"}]} = exact} = request(:get, "/status?issue_id=#{issue.id}")

    redacted? = fn payload ->
      encoded = Jason.encode!(payload)
      Enum.all?([@read, @write, "private-workpad", "verification-command-output", scope.root], &(not String.contains?(encoded, &1)))
    end

    assert redacted?.(status)
    assert redacted?.(exact)
    assert {400, %{"error" => %{"code" => "invalid_request"}}} = request(:get, "/status?issue_id=one&operation_id=other")
  end

  test "durable exact retry returns the original result after resumed intake and restart", %{scope: scope, name: name, path: path} do
    pause = operation(scope, "pause-once", "pause")
    resume = operation(scope, "resume-once", "resume_intake")

    logs =
      capture_log(fn ->
        assert {202, %{"status" => "pending"}} = request(:post, "/operations", @write, pause)
        assert %{"status" => "applied", "code" => "confirmed"} = receipt("pause-once")
        assert {202, _} = request(:post, "/operations", @write, resume)
        assert %{"status" => "applied"} = receipt("resume-once")
        assert {200, paused_receipt} = request(:post, "/operations", @write, pause)
        assert paused_receipt["status"] == "applied"
        refute Orchestrator.snapshot(name, 1_000).operator.paused

        assert {409, %{"error" => %{"code" => "operation_conflict"}}} =
                 request(:post, "/operations", @write, %{resume | "operation_id" => "pause-once"})

        assert {200, %{"operation" => ^paused_receipt}} = request(:get, "/status?operation_id=pause-once")
        :ok = stop_supervised(OperatorOperations)
        start_supervised!(OperatorOperations)
        assert {200, ^paused_receipt} = request(:get, "/operations/pause-once")
        assert {:ok, %{paused: false}} = OperatorState.load(path)
      end)

    assert logs =~ "operation_id=pause-once"
    assert logs =~ "build_revision="
    assert logs =~ "code=operation_conflict"
    refute logs =~ @read
    refute logs =~ @write
    refute logs =~ "Parameters:"
  end

  test "post-stop receipt and hold refer to the exact attempt without stopping a different issue", %{scope: scope, name: name, path: path} do
    entry = running(name, "fixture-one", "-run-one")
    other = running(name, "fixture-two", "_run-two")

    assert {200, %{"running" => [%{"attempt_id" => "-run-one"}]}} = request(:get, "/status?issue_id=fixture-one")
    assert {200, %{"running" => [%{"attempt_id" => "_run-two"}]}} = request(:get, "/status?issue_id=fixture-two")

    assert {202, _} =
             request(
               :post,
               "/operations",
               @write,
               operation(scope, "stop-one", "stop_attempt", %{
                 "issue_id" => "fixture-one",
                 "attempt_id" => "-run-one"
               })
             )

    assert %{"status" => "applied", "target" => %{"attempt_id" => "-run-one"}} = receipt("stop-one")
    refute Process.alive?(entry.pid)
    assert Process.alive?(other.pid)

    assert {:ok, saved} = OperatorState.load(path)
    assert OperatorState.paused?(saved, scope.id)
    assert %{"fixture-one" => %{"reason" => "Stopped by operator"}} = OperatorState.holds(saved, scope.id)
    refute Map.has_key?(OperatorState.holds(saved, scope.id), "fixture-two")

    replacement = running(name, "fixture-one", "run-new")

    assert {202, _} =
             request(
               :post,
               "/operations",
               @write,
               operation(scope, "stop-delayed", "stop_attempt", %{
                 "issue_id" => "fixture-one",
                 "attempt_id" => "-run-one"
               })
             )

    assert %{"status" => "rejected", "code" => "stale_target"} = receipt("stop-delayed")
    assert Process.alive?(replacement.pid)
    assert Process.alive?(other.pid)
  end

  test "a delayed scheduler keeps exact stops pending and rechecks a replacement before applying", %{name: name, scope: scope} do
    stopped = running(name, "delayed-target", "-delayed")
    original = running(name, "changing-target", "_original")
    scheduler = Process.whereis(name)
    :sys.suspend(scheduler)

    replacement =
      try do
        assert {202, _} = submit_exact_stop(scope, "delayed-stop", "delayed-target", "-delayed")
        assert {202, _} = submit_exact_stop(scope, "stale-stop", "changing-target", "_original")
        eventually(fn -> if queued_stops(scheduler) == 2, do: true end)
        Process.sleep(5_100)
        assert {200, %{"status" => "pending"}} = request(:get, "/operations/delayed-stop")
        assert {200, %{"status" => "pending"}} = request(:get, "/operations/stale-stop")
        assert Process.alive?(stopped.pid)
        assert Process.alive?(original.pid)
        running(name, "changing-target", "_replacement")
      after
        :sys.resume(scheduler)
      end

    assert %{"status" => "applied"} = receipt("delayed-stop")
    assert %{"status" => "rejected", "code" => "stale_target"} = receipt("stale-stop")
    refute Process.alive?(stopped.pid)
    assert Process.alive?(replacement.pid)
    assert Orchestrator.snapshot(name, 1_000).operator.holds["delayed-target"]["reason"] == "Stopped by operator"
  end

  test "scheduler loss after sending an exact stop leaves the action unconfirmed", %{name: name, scope: scope} do
    stopped = running(name, "delayed-target", "-delayed")
    scheduler = Process.whereis(name)
    :sys.suspend(scheduler)

    try do
      assert {202, _} = submit_exact_stop(scope, "scheduler-exit", "delayed-target", "-delayed")
      eventually(fn -> if queued_stops(scheduler) == 1, do: true end)
      monitor = Process.monitor(scheduler)
      Process.exit(scheduler, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^scheduler, :killed}
    after
      if Process.alive?(scheduler), do: :sys.resume(scheduler)
    end

    assert %{"status" => "uncertain", "code" => "operator_call_unconfirmed"} = receipt("scheduler-exit")
    assert Process.alive?(stopped.pid)
  end

  defp queued_stops(scheduler) do
    {:messages, messages} = Process.info(scheduler, :messages)
    Enum.count(messages, &match?({:"$gen_call", _, {:operator_control, :stop, _}}, &1))
  end

  defp submit_exact_stop(scope, id, issue, attempt) do
    target = %{"issue_id" => issue, "attempt_id" => attempt}
    request(:post, "/operations", @write, operation(scope, id, "stop_attempt", target))
  end

  test "scope changes and unrelated issue targets cannot mutate the runtime", %{scope: scope, name: name, config: config} do
    params = operation(%{scope | id: "another-runtime"}, "wrong-scope", "pause")
    assert {403, %{"error" => %{"code" => "wrong_scope"}}} = request(:post, "/operations", @write, params)
    assert {404, _} = request(:get, "/operations/wrong-scope")
    refute Orchestrator.snapshot(name, 1_000).operator.paused

    assert {202, _} =
             request(
               :post,
               "/operations",
               @write,
               operation(scope, "unknown-issue", "verify", %{
                 "issue_id" => "foreign-issue",
                 "revision" => "revision-one"
               })
             )

    assert %{"status" => "rejected", "code" => "not_found"} = receipt("unknown-issue")
    write_workflow_file!(Workflow.workflow_file_path(), Keyword.put(config, :tracker_project_slug, "second-fixture"))
    assert {:ok, different_scope} = OperatorScope.current()
    refute different_scope.id == scope.id
    assert {503, %{"error" => %{"code" => "scope_unavailable"}}} = request(:get, "/status")

    :ok = stop_supervised(OperatorOperations)
    start_supervised!(OperatorOperations)
    assert {503, %{"error" => %{"code" => "scope_unavailable"}}} = request(:get, "/status")
    assert {503, %{"error" => %{"code" => "scope_unavailable"}}} = request(:get, "/operations/unknown-issue")
    refute Orchestrator.snapshot(name, 1_000).operator.paused
  end

  test "a fresh raw scope cannot discover another project's durable stop or decision hold", context do
    %{name: name, config: config, path: path, scope: before, issue: first} = context
    running(name, first.id, "first-attempt")
    assert {202, _} = submit_exact_stop(before, "stop-first-project", first.id, "first-attempt")
    assert %{"status" => "applied"} = receipt("stop-first-project")
    old_operation = prepare_owner_receipt(name, "pending-first-scope", :pending)
    old_decision_issue = "owner-pending-first-scope"
    assert {200, %{"holds" => first_holds}} = request(:get, "/status")
    assert Enum.sort(Enum.map(first_holds, & &1["issue_id"])) == [first.id, old_decision_issue]

    current = %{first | id: "second-issue", identifier: "SECOND-1"}
    configuration = Keyword.put(config, :tracker_project_slug, "second-fixture")
    restart_raw_scope(name, path, current, configuration)

    assert {200, %{"scope" => scope_id, "runtime" => %{"tracker_project" => "second-fixture"}}} = request(:get, "/status")
    refute scope_id == before.id
    assert {:ok, saved} = OperatorState.load(path)
    assert OperatorState.hold(saved, before.id, first.id)["reason"] == "Stopped by operator"
    refute Map.has_key?(Orchestrator.snapshot(name, 1_000).operator.holds, first.id)
    assert {404, _} = request(:get, "/status?issue_id=#{first.id}")
    assert {404, _} = request(:get, "/status?issue_id=#{old_decision_issue}")
    assert {404, _} = request(:get, "/operations/#{old_operation}")

    {:ok, scope} = OperatorOperations.scope()
    running(name, current.id, "second-attempt")
    assert {202, _} = submit_exact_stop(scope, "stop-second-project", current.id, "second-attempt")
    assert %{"status" => "applied"} = receipt("stop-second-project")

    operation = prepare_owner_receipt(name, "pending-second-scope", :pending)
    pending_issue = "owner-pending-second-scope"
    assert {200, %{"holds" => holds, "owner_receipts" => [owner]}} = request(:get, "/status")
    assert Enum.sort(Enum.map(holds, & &1["issue_id"])) == [pending_issue, current.id]
    assert owner["operation_id"] == operation

    assert {200, %{"issues" => [], "holds" => [%{"issue_id" => ^pending_issue}], "owner_receipts" => [^owner]}} =
             request(:get, "/status?issue_id=#{pending_issue}")
  end

  test "a moved issue dispatches under B with its own controls and A retains the original stop and instruction", context do
    %{name: name, config: config, path: path, scope: scope_a, issue: first} = context
    issue_id = first.id
    instructions = fn text -> %{"issue_id" => issue_id, "text" => text} end

    legacy_note = "Private instruction saved before scope binding"
    :ok = stop_supervised(Orchestrator)
    :ok = OperatorState.save(path, %{OperatorState.default() | instructions: %{issue_id => legacy_note}})
    start_supervised!({Orchestrator, name: name, operator_state_path: path})
    assert Orchestrator.scoped_snapshot(name, 1_000, scope_a.id).operator.instructions == %{}

    assert {:ok, _} = OperatorOperations.browser(:save_instruction, instructions.("A-only instruction"), name, scope_a.id)
    running(name, issue_id, "attempt-a")
    assert {202, _} = submit_exact_stop(scope_a, "stop-a", issue_id, "attempt-a")
    assert %{"status" => "applied"} = receipt("stop-a")
    assert {200, %{"intake" => %{"paused" => true}, "holds" => [hold_a]}} = request(:get, "/status?issue_id=#{issue_id}")

    moved = %{first | identifier: "SECOND-1"}
    use_tracker_fixture(%Issue{id: issue_id, identifier: moved.identifier, title: "Moved issue", state: "Todo", dispatchable: true})

    config_b =
      Keyword.merge(config,
        tracker_project_slug: "second-fixture",
        codex_command: "python3 -c 'import sys; sys.stdin.read()'",
        codex_read_timeout_ms: 15_000
      )

    restart_raw_scope(name, path, moved, config_b)
    {:ok, scope_b} = OperatorOperations.scope()
    assert scope_b.id != scope_a.id
    assert {200, %{"intake" => %{"paused" => false}, "holds" => []}} = request(:get, "/status?issue_id=#{issue_id}")
    refute Map.has_key?(Orchestrator.snapshot(name, 1_000).operator.instructions, issue_id)
    assert {:ok, saved} = OperatorState.load(path)
    refute Map.has_key?(OperatorState.instructions(saved, scope_b.id), issue_id)
    assert OperatorState.instructions(saved, scope_a.id)[issue_id] == "A-only instruction"
    assert {:error, :scope_unavailable} = Orchestrator.operator_control(name, :release, %{"id" => issue_id, "expected_scope" => scope_a.id})

    attempt_b = wait_for_moved_attempt(issue_id)
    assert {:ok, _} = OperatorOperations.browser(:save_instruction, instructions.("B-only instruction"), name, scope_b.id)
    assert {202, _} = submit_exact_stop(scope_b, "stop-b", issue_id, attempt_b)
    assert %{"status" => "applied"} = receipt("stop-b")
    assert {200, %{"intake" => %{"paused" => true}, "holds" => [hold_b]}} = request(:get, "/status?issue_id=#{issue_id}")
    assert hold_b["identifier"] == "SECOND-1"
    assert hold_b["hold_id"] != hold_a["hold_id"]

    assert {:ok, _} = Orchestrator.operator_control(name, :release, %{"id" => issue_id, "expected_scope" => scope_b.id})
    assert {200, %{"holds" => []}} = request(:get, "/status?issue_id=#{issue_id}")

    restart_raw_scope(name, path, first, config)
    assert {200, %{"scope" => scope_id, "intake" => %{"paused" => true}, "holds" => [^hold_a]}} = request(:get, "/status?issue_id=#{issue_id}")
    assert scope_id == scope_a.id
    assert Orchestrator.snapshot(name, 1_000).operator.instructions[issue_id] == "A-only instruction"
    assert {:ok, saved} = OperatorState.load(path)
    assert OperatorState.instructions(saved, scope_b.id)[issue_id] == "B-only instruction"
    assert saved.instructions == %{issue_id => legacy_note}
  end

  defp wait_for_moved_attempt(issue_id) do
    eventually(fn ->
      case request(:get, "/status?issue_id=#{issue_id}") do
        {200, %{"running" => [%{"attempt_id" => attempt}]}} -> attempt
        {200, %{"running" => []}} -> nil
      end
    end)
  end

  defp use_tracker_fixture(issue) do
    previous = Application.get_env(:symphony_elixir, :linear_client_module)
    scheduler = :sys.get_state(Orchestrator).operator
    :sys.replace_state(Orchestrator, &%{&1 | operator: %{scheduler | paused: true}})
    Application.put_env(:symphony_elixir, :linear_client_module, FixtureTracker)
    Application.put_env(:symphony_elixir, :operator_fixture_issues, [issue])

    on_exit(fn ->
      :sys.replace_state(Orchestrator, &%{&1 | operator: scheduler})
      restore_linear_client(previous)
      Application.delete_env(:symphony_elixir, :operator_fixture_issues)
    end)
  end

  defp restore_linear_client(nil), do: Application.delete_env(:symphony_elixir, :linear_client_module)
  defp restore_linear_client(previous), do: Application.put_env(:symphony_elixir, :linear_client_module, previous)

  test "a delayed admitted pause or stop cannot apply under a reloaded raw scope", context do
    %{name: name, config: config, scope: scope, issue: issue} = context
    attempt = running(name, issue.id, "stale-scope-attempt")
    scheduler = Process.whereis(name)
    :sys.suspend(scheduler)

    try do
      assert {202, _} = request(:post, "/operations", @write, operation(scope, "pause-old-scope", "pause"))
      assert {202, _} = submit_exact_stop(scope, "stop-old-scope", issue.id, "stale-scope-attempt")
      eventually(fn -> if admission_calls(scheduler, scope.id) == 2, do: true end)
      write_workflow_file!(Workflow.workflow_file_path(), Keyword.put(config, :tracker_project_slug, "another-raw-project"))
    after
      :sys.resume(scheduler)
    end

    eventually(fn -> if map_size(:sys.get_state(OperatorOperations).tasks) == 0, do: true end)
    assert Process.alive?(attempt.pid)
    refute Orchestrator.snapshot(name, 1_000).operator.paused
    write_workflow_file!(Workflow.workflow_file_path(), config)
    assert %{"status" => "rejected", "code" => "scope_unavailable"} = receipt("pause-old-scope")
    assert %{"status" => "rejected", "code" => "scope_unavailable"} = receipt("stop-old-scope")
  end

  defp admission_calls(scheduler, scope) do
    {:messages, messages} = Process.info(scheduler, :messages)
    Enum.count(messages, &match?({:"$gen_call", _, {:operator_control, _, %{"expected_scope" => ^scope}}}, &1))
  end

  test "legacy raw stops still hold their issue without being attributed to the API scope", %{name: name, issue: issue, config: config} do
    issue_id = issue.id
    legacy = %{"identifier" => "OLD-1", "reason" => "Stopped by operator", "stopped_at" => "pre-migration"}
    :sys.replace_state(name, &put_in(&1.operator.holds[issue.id], legacy))

    write_workflow_file!(Workflow.workflow_file_path(), Keyword.put(config, :codex_command, "python3 -c 'import sys; sys.stdin.read()'"))
    use_tracker_fixture(%Issue{id: issue.id, identifier: issue.identifier, title: "Previously stopped", state: "Todo", dispatchable: true})
    send(name, :run_poll_cycle)

    assert %{running: [], operator: %{paused: false, holds: %{^issue_id => _}}} = Orchestrator.snapshot(name, 1_000)
    assert Orchestrator.snapshot(name, 1_000).operator.holds[issue.id] == legacy
    assert {200, %{"issues" => [_], "holds" => []}} = request(:get, "/status?issue_id=#{issue.id}")

    public = Plug.Test.conn(:get, "/api/v1/state") |> Endpoint.call(Endpoint.init([]))
    assert public.status == 200
    refute Map.has_key?(Jason.decode!(public.resp_body), "operator")
  end

  test "malformed scoped controls fail closed instead of being mistaken for legacy state", %{path: path, scope: scope, issue: issue} do
    hold = %{"identifier" => issue.identifier, "reason" => "Stopped by operator", "stopped_at" => "2026-11-19T01:00:00Z"}
    stopped = OperatorState.stop(OperatorState.default(), scope.id, issue.id, hold)
    assert OperatorState.paused?(stopped, nil)
    assert OperatorState.release(stopped, scope.id, issue.id) == OperatorState.default()

    invalid = [
      %{stopped | raw_controls: nil},
      %{stopped | raw_controls: %{scope.id => %{"holds" => [], "instructions" => %{}}}},
      put_in(stopped.raw_controls[scope.id]["holds"][issue.id]["scope"], "another-scope")
    ]

    for entry <- invalid do
      assert :ok = OperatorState.save(path, entry)
      assert {:error, :invalid_operator_state} = OperatorState.load(path)
    end
  end

  defp restart_raw_scope(name, path, issue, config) do
    for child <- [OperatorOperations, OperatorBoard, Orchestrator], do: :ok = stop_supervised(child)
    write_workflow_file!(Workflow.workflow_file_path(), config)
    consume_fixture_credentials()
    start_supervised!({Orchestrator, name: name, operator_state_path: path})
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [issue]} end})
    eventually(fn -> OperatorBoard.snapshot().updated_at end)
    start_supervised!(OperatorOperations)
  end

  defp consume_fixture_credentials do
    System.put_env("SYMPHONY_OPERATOR_READ_TOKEN", @read)
    System.put_env("SYMPHONY_OPERATOR_WRITE_TOKEN", @write)
    :ok = HttpServer.consume_operator_credentials()
  end

  test "an interrupted persisted operation is inspectable and safely refuses to replay", %{scope: scope, name: name} do
    operation = operation(scope, "pending-one", "pause")
    journal = Path.join([scope.root, ".symphony", "operator-operations-#{scope.id}.json"])

    pending = %{
      "operation_id" => "pending-one",
      "source" => "api",
      "action" => "pause",
      "scope" => scope.id,
      "status" => "pending",
      "code" => "accepted",
      "target" => %{},
      "fingerprint" => OperatorScope.digest({:pause, %{}}),
      "started_at" => "2026-11-18T13:00:00Z"
    }

    :ok = stop_supervised(OperatorOperations)
    assert :ok = OperatorState.save(journal, %{"receipts" => %{"pending-one" => pending}})
    start_supervised!(OperatorOperations)

    assert {200, %{"status" => "uncertain", "code" => "interrupted", "next_action" => "inspect_current_state"} = result} =
             request(:get, "/operations/pending-one")

    assert {200, ^result} = request(:post, "/operations", @write, operation)
    assert Bitwise.band(File.stat!(journal).mode, 0o777) == 0o600
    refute Orchestrator.snapshot(name, 1_000).operator.paused
  end

  test "profile scope requires matching, private launcher state", %{scope: raw_scope, name: name} do
    original = :sys.get_state(WorkflowStore)
    on_exit(fn -> :sys.replace_state(WorkflowStore, fn _ -> original end) end)

    project = %{
      "id" => "fixture-profile",
      "linear_project" => "fixture-one",
      "state_root" => raw_scope.root,
      "repository" => raw_scope.root,
      "repository_key" => "example/profile",
      "origin" => "https://example.invalid/profile.git"
    }

    :sys.replace_state(WorkflowStore, &%{&1 | settings: %{&1.settings | project: project}})
    assert {:error, :scope_unavailable} = OperatorScope.current()
    path = Path.join(raw_scope.root, "identity.json")
    expected = project |> Map.delete("state_root") |> Map.put("tracker_endpoint", "http://127.0.0.1:9/graphql")

    File.write!(path, Jason.encode!(expected))
    File.chmod!(path, 0o644)
    assert {:error, :scope_unavailable} = OperatorScope.current()

    File.chmod!(path, 0o600)
    assert {:ok, %{kind: :profile, profile_id: "fixture-profile", id: profile_scope}} = OperatorScope.current()
    refute profile_scope == raw_scope.id
    assert capture_log(fn -> assert {:ok, _} = OperatorOperations.browser(:pause, %{}, name) end) =~ "runtime=fixture-profile"

    hold = %{"reason" => "Stopped by operator", "identifier" => "PROFILE-1", "stopped_at" => "2026-11-18T08:00:00Z"}
    :sys.replace_state(name, &put_in(&1.operator.holds["profile-issue"], hold))
    :ok = stop_supervised(OperatorOperations)
    consume_fixture_credentials()
    start_supervised!(OperatorOperations)
    assert {200, %{"profile_id" => "fixture-profile", "holds" => [%{"issue_id" => "profile-issue"}]}} = request(:get, "/status")

    File.write!(path, Jason.encode!(%{expected | "linear_project" => "someone-else"}))
    assert {:error, :scope_unavailable} = OperatorScope.current()
    :sys.replace_state(WorkflowStore, &%{&1 | settings: %{&1.settings | project: %{project | "linear_project" => "elsewhere"}}})
    assert {:error, :scope_unavailable} = OperatorScope.current()
  end

  test "unsupported routes, body sizes, and target addresses fail closed", %{scope: scope} do
    assert {405, %{"error" => %{"code" => "method_not_allowed"}}} = request(:delete, "/status")
    assert {404, %{"error" => %{"code" => "not_found"}}} = request(:get, "/unknown")

    assert {413, %{"error" => %{"code" => "invalid_request"}}} =
             request(:post, "/operations", @write, Jason.encode!(%{body: String.duplicate("o", 17_000)}))

    assert {400, %{"error" => %{"code" => "invalid_request"}}} = request(:get, "/operations/invalid%20name")
    assert {400, %{"error" => %{"code" => "invalid_request"}}} = request(:post, "/operations", @write, "[]")
    bad_target = operation(scope, "wrong-target", "verify", %{"issue_id" => ["fixture-one"], "revision" => "revision-one"})
    assert {400, %{"error" => %{"code" => "invalid_request"}}} = request(:post, "/operations", @write, bad_target)
    missing_attempt = operation(scope, "missing-attempt", "stop_attempt", %{"issue_id" => "fixture-one"})
    assert {400, %{"error" => %{"code" => "invalid_request"}}} = request(:post, "/operations", @write, missing_attempt)

    target = %{"issue_id" => "absent", "revision" => "revision-one"}
    assert {202, _} = request(:post, "/operations", @write, operation(scope, "requeue", "requeue_hold", Map.put(target, "hold_id", "_hold")))
    assert %{"status" => "rejected", "code" => "not_found"} = receipt("requeue")
    assert {202, _} = request(:post, "/operations", @write, operation(scope, "return", "return_to_todo", Map.put(target, "note", "Checked")))
    assert %{"status" => "rejected", "code" => "not_found"} = receipt("return")
  end

  test "browser instructions require a current board and stay private", %{name: name, path: path, scope: scope} do
    target = %{"issue_id" => "fixture-one", "text" => "fixture-private-instruction"}

    assert {:ok, %{instructions: %{"fixture-one" => "fixture-private-instruction"}}} =
             OperatorOperations.browser(:save_instruction, target, name)

    assert {:ok, saved} = OperatorState.load(path)
    assert OperatorState.instructions(saved, scope.id) == %{"fixture-one" => "fixture-private-instruction"}
    assert {:error, :scope_unavailable} = OperatorOperations.browser(:save_instruction, target, name, "another-scope")
    assert {:error, :scope_unavailable} = OperatorOperations.paired(:pause, %{}, "another-scope")
    assert {:error, :not_found} = OperatorOperations.browser(:save_instruction, %{target | "issue_id" => "missing"}, name)
    assert {:error, :invalid_request} = OperatorOperations.browser(:unsupported, %{}, name)
    assert %{verification: nil} = :sys.get_state(OperatorBoard)
    assert inspect(:sys.get_status(OperatorBoard)) =~ "redacted"
    refute inspect(:sys.get_status(OperatorBoard)) =~ "private-workpad"

    :ok = stop_supervised(OperatorBoard)
    assert {:error, :operator_board_unavailable} = OperatorOperations.browser(:save_instruction, target, name)
    assert {:error, :operator_board_unavailable} = OperatorBoard.verify_checkpoint("missing", "revision", :await)
    assert {:error, :operator_board_unavailable} = OperatorBoard.verify_checkpoint("missing", "revision", {:background, :browser})
    assert {:error, :operator_board_unavailable} = OperatorBoard.resume_target("missing", "revision", "Checked")

    Application.delete_env(:symphony_elixir, :server_port_override)
    assert {:error, :controls_disabled} = OperatorOperations.paired(:pause, %{})
  end

  test "corrupt or unsafe journals prevent dispatch and leave operator state intact", %{name: name, scope: scope} do
    journal = journal_path(scope)

    for malformed <- [
          %{"ignored" => "value"},
          %{"receipts" => %{"invalid" => %{}}},
          %{"receipts" => %{"invalid" => Map.put(stored_receipt(scope, "invalid", "applied"), "target", "unexpected")}},
          %{"receipts" => %{"invalid" => Map.put(stored_receipt(scope, "invalid", "applied"), "target", %{"note" => "private"})}}
        ] do
      :ok = stop_supervised(OperatorOperations)
      assert :ok = OperatorState.save(journal, malformed)
      start_supervised!(OperatorOperations)
      assert {503, %{"error" => %{"code" => "unavailable"}}} = request(:get, "/status")
      refute Orchestrator.snapshot(name, 1_000).operator.paused
    end

    :ok = stop_supervised(OperatorOperations)
    File.rm!(journal)
    assert {503, %{"error" => %{"code" => "unavailable"}}} = request(:get, "/status")
    start_supervised!(OperatorOperations)
    outside = Path.join(scope.root, "other-profile.json")
    File.write!(outside, "private")
    File.ln_s!(outside, journal)

    assert {503, %{"error" => %{"code" => "unavailable"}}} =
             request(:post, "/operations", @write, operation(scope, "unsafe-journal", "pause"))

    refute Orchestrator.snapshot(name, 1_000).operator.paused
    assert File.read!(outside) == "private"
  end

  test "a result written while the receipt path is replaced remains uncertain", %{name: name, scope: scope} do
    path = journal_path(scope)
    params = operation(scope, "receipt-write-interrupted", "pause")
    :sys.suspend(name)

    try do
      assert {202, _} = request(:post, "/operations", @write, params)
      assert {200, %{"status" => "pending"}} = request(:get, "/operations/receipt-write-interrupted")
      saved = path <> ".saved"
      File.rename!(path, saved)
      File.ln_s!(saved, path)
    after
      :sys.resume(name)
    end

    assert %{"status" => "uncertain", "code" => "receipt_write_failed"} = receipt("receipt-write-interrupted")
    assert Orchestrator.snapshot(name, 1_000).operator.paused
    assert inspect(:sys.get_status(OperatorOperations)) =~ "redacted"
    refute inspect(:sys.get_status(OperatorOperations)) =~ "receipt-write-interrupted"
  end

  test "task loss and stale monitor messages cannot replay an accepted command", %{name: name, scope: scope} do
    :sys.suspend(name)

    try do
      assert {202, _} = request(:post, "/operations", @write, operation(scope, "lost-task", "pause"))
      operations = Process.whereis(OperatorOperations)
      send(operations, {:DOWN, make_ref(), :process, self(), :late_task})
      [ref] = Map.keys(:sys.get_state(operations).tasks)
      worker = monitored_task(operations)
      assert is_reference(ref)
      Process.exit(worker, :kill)
      assert %{"status" => "uncertain", "code" => "interrupted"} = receipt("lost-task")
    after
      :sys.resume(name)
    end
  end

  test "a lost API reply returns an unconfirmed code and a recovery lookup", %{scope: scope} do
    command = operation(scope, "lost-api-reply", "pause")
    supervisor = SymphonyElixir.TaskSupervisor
    :sys.suspend(supervisor)

    try do
      pending = Task.async(fn -> request(:post, "/operations", @write, command) end)
      eventually(fn -> if File.exists?(journal_path(scope)), do: true end)
      Process.exit(Process.whereis(OperatorOperations), :kill)
      assert {503, %{"error" => %{"code" => "operator_call_unconfirmed", "next_action" => "poll_operation"}}} = Task.await(pending)
    after
      :sys.resume(supervisor)
    end
  end

  test "a full journal evicts only completed receipts and refuses another write while all receipts are pending", %{scope: scope} do
    entries =
      Map.new(1..200, fn index ->
        id = "stored-" <> String.pad_leading(Integer.to_string(index), 3, "0")
        {id, stored_receipt(scope, id, "applied")}
      end)

    :ok = stop_supervised(OperatorOperations)
    assert :ok = OperatorState.save(journal_path(scope), %{"receipts" => entries})
    start_supervised!(OperatorOperations)

    assert {202, _} = request(:post, "/operations", @write, operation(scope, "after-capacity", "pause"))
    assert %{"status" => "applied"} = receipt("after-capacity")
    assert {404, _} = request(:get, "/operations/stored-001")
    assert {200, _} = request(:get, "/operations/stored-002")

    :sys.replace_state(OperatorOperations, fn state ->
      %{state | receipts: Map.new(state.receipts, fn {id, item} -> {id, %{item | "status" => "pending"}} end)}
    end)

    assert {503, %{"error" => %{"code" => "unavailable"}}} =
             request(:post, "/operations", @write, operation(scope, "over-capacity", "resume_intake"))

    assert {200, %{"status" => "pending"}} = request(:get, "/operations/stored-002")
  end

  test "queued operations recheck the effective scope before applying", %{name: name, scope: scope, config: config} do
    supervisor = SymphonyElixir.TaskSupervisor
    :sys.suspend(supervisor)

    pending =
      try do
        waiting = Task.async(fn -> request(:post, "/operations", @write, operation(scope, "scope-changed", "pause")) end)
        eventually(fn -> if File.exists?(journal_path(scope)), do: true end)
        write_workflow_file!(Workflow.workflow_file_path(), Keyword.put(config, :tracker_project_slug, "other-scope"))
        waiting
      after
        :sys.resume(supervisor)
      end

    assert {202, _} = Task.await(pending)
    eventually(fn -> if map_size(:sys.get_state(OperatorOperations).tasks) == 0, do: true end)
    refute Orchestrator.snapshot(name, 1_000).operator.paused
    write_workflow_file!(Workflow.workflow_file_path(), config)
    assert %{"status" => "rejected", "code" => "scope_unavailable"} = receipt("scope-changed")
  end

  test "original owner receipts project exact redacted outcomes and support a safe retry", %{name: name, scope: scope} do
    for {scenario, state, code} <- [
          {:queued, "applied", "owner_receipt_queued"},
          {:manual_review, "applied", "owner_receipt_reconciled"},
          {:conflict, "rejected", "owner_receipt_conflict"},
          {:pending, "uncertain", "owner_receipt_unconfirmed"}
        ] do
      original = prepare_owner_receipt(name, Atom.to_string(scenario), scenario)
      assert {200, %{"status" => ^state, "code" => ^code, "target" => target} = projected} = request(:get, "/operations/#{original}")
      assert target == %{"issue_id" => "owner-#{scenario}", "request_id" => "fixture-question"}
      refute Jason.encode!(projected) =~ "private question content"

      if scenario == :pending do
        command = operation(scope, "reconcile-pending", "reconcile_owner_receipt", %{"original_operation_id" => original})
        assert {202, _} = request(:post, "/operations", @write, command)
        assert %{"status" => "uncertain", "next_action" => "reconcile_original_receipt"} = receipt("reconcile-pending")
        assert {202, %{"code" => "reconciling"}} = request(:post, "/operations", @write, command)
        assert %{"status" => "uncertain", "code" => ^code} = receipt("reconcile-pending")
      end
    end
  end

  defp prepare_owner_receipt(name, id, scenario) do
    issue = owner_issue(id, scenario)
    item = OperatorBoard.work_item(issue)
    state = %{receipt: nil, issue: issue}
    fixture = start_supervised!(Supervisor.child_spec({Agent, fn -> state end}, id: id))
    query = fn text, vars -> Agent.get_and_update(fixture, &reply_owner(&1, text, vars, scenario)) end
    assert {:ok, _} = Orchestrator.operator_control(name, :pause)

    assert {:ok, view} =
             OperatorDecision.submit(item, "1", :browser,
               orchestrator: name,
               query: query,
               board: fn -> %{error: nil, verifying: false, verification_error: nil} end
             )

    view.operation_id
  end

  defp reply_owner(state, "query SymphonyOwnerDecisionReceipt" <> _, _vars, _scenario) do
    rows = %{"nodes" => List.wrap(state.receipt), "pageInfo" => %{"hasNextPage" => false}}
    {provider_data("comments", rows), state}
  end

  defp reply_owner(state, "query SymphonyOwnerDecisionIssue" <> _, _vars, _scenario),
    do: {provider_data("issue", state.issue), state}

  defp reply_owner(state, "mutation SymphonyOwnerDecisionRecord" <> _, vars, scenario) do
    receipt = %{"id" => vars["id"], "body" => vars["body"], "issue" => %{"id" => vars["issue"]}}
    issue = %{state.issue | "updatedAt" => "after-receipt"}
    issue = if scenario == :conflict, do: Map.put(issue, "title", "Concurrent human edit"), else: issue
    {provider_data("commentCreate", %{"success" => true}), %{state | issue: issue, receipt: receipt}}
  end

  defp reply_owner(state, "mutation SymphonyOwnerDecisionResolve" <> _, _vars, :pending), do: {{:error, :timeout}, state}

  defp reply_owner(state, "mutation SymphonyOwnerDecisionResolve" <> _, vars, _scenario) do
    node = %{"id" => vars["id"], "body" => vars["body"], "updatedAt" => "after-workpad"}
    issue = put_in(state.issue, ["comments", "nodes"], [node])
    {provider_data("commentUpdate", %{"success" => true}), %{state | issue: issue}}
  end

  defp reply_owner(state, "mutation SymphonyOwnerDecisionQueue" <> _, vars, _scenario) do
    issue = %{state.issue | "state" => %{"name" => "Todo", "type" => "unstarted", "id" => vars["state"]}, "updatedAt" => "after-queue"}
    {provider_data("issueUpdate", %{"success" => true}), %{state | issue: issue}}
  end

  defp provider_data(key, value), do: {:ok, %{"data" => %{key => value}}}

  defp owner_issue(id, scenario) do
    decision = %{
      "id" => "fixture-question",
      "question" => "private question content",
      "options" => [
        %{"id" => "1", "label" => "First choice", "description" => "First option"},
        %{"id" => "2", "label" => "Second choice", "description" => "Second option"}
      ]
    }

    workpad = "## Symphony Workpad\nDecision status: waiting for owner\n\n```symphony-decision\n#{Jason.encode!(decision)}\n```"
    relations = if scenario == :manual_review, do: [owner_blocker()], else: []
    page = fn nodes -> %{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => false}} end

    %{
      "id" => "owner-#{id}",
      "identifier" => "FIX-7",
      "title" => "Fixture legacy question",
      "archivedAt" => nil,
      "project" => %{"slugId" => Config.settings!().tracker.project_slug},
      "state" => %{"id" => "backlog", "name" => "Backlog", "type" => "backlog"},
      "team" => %{"states" => %{"nodes" => [%{"id" => "todo", "name" => "Todo"}]}},
      "updatedAt" => "original-issue-revision",
      "comments" => page.([%{"id" => "workpad", "body" => workpad, "updatedAt" => "original-workpad-revision"}]),
      "labels" => page.([]),
      "inverseRelations" => page.(relations)
    }
  end

  defp owner_blocker do
    %{"type" => "blocks", "issue" => %{"id" => "open-dependency", "state" => %{"name" => "Todo", "type" => "unstarted"}}}
  end

  test "a missing or credential-bearing tracker endpoint cannot authorize a raw scope", %{name: name, issue: issue} do
    original = :sys.get_state(WorkflowStore)
    on_exit(fn -> :sys.replace_state(WorkflowStore, fn _ -> original end) end)

    for endpoint <- [nil, "https://fixture-user@example.invalid/graphql"] do
      :sys.replace_state(WorkflowStore, fn state ->
        tracker = %{state.settings.tracker | endpoint: endpoint}
        %{state | settings: %{state.settings | tracker: tracker}}
      end)

      assert {:error, :scope_unavailable} = OperatorScope.current()

      assert {:error, :scope_unavailable} =
               Orchestrator.operator_control(name, :instruction, %{"id" => issue.id, "text" => "Do not replace private legacy state"})
    end
  end

  test "an unexpected application reply is uncertain and kept out of the receipt log", %{scope: scope} do
    source =
      spawn(fn ->
        receive do
          {:"$gen_call", from, {:operator_control, :pause, %{"expected_scope" => _scope}}} ->
            GenServer.reply(from, {:unexpected, "private response payload"})
        end
      end)

    logs =
      capture_log(fn ->
        assert {:ok, %{"status" => "pending"}} = OperatorOperations.submit(operation(scope, "unexpected-reply", "pause"), source)
        assert %{"status" => "uncertain", "code" => "interrupted"} = receipt("unexpected-reply")
      end)

    refute logs =~ "private response payload"
  end

  defp monitored_task(owner) do
    eventually(fn ->
      Enum.find(Task.Supervisor.children(SymphonyElixir.TaskSupervisor), &monitored_by?(&1, owner))
    end)
  end

  defp monitored_by?(pid, owner) do
    case Process.info(pid, :monitored_by) do
      {:monitored_by, monitors} -> owner in monitors
      nil -> false
    end
  end

  defp journal_path(scope), do: Path.join([scope.root, ".symphony", "operator-operations-#{scope.id}.json"])

  defp stored_receipt(scope, id, status) do
    %{
      "operation_id" => id,
      "source" => "api",
      "action" => "pause",
      "scope" => scope.id,
      "status" => status,
      "code" => "confirmed",
      "target" => %{},
      "fingerprint" => OperatorScope.digest({:pause, %{}}),
      "started_at" => "2026-11-18T13:00:00Z"
    }
  end

  defp operation(scope, id, action, target \\ %{}), do: %{"scope" => scope.id, "operation_id" => id, "action" => action, "target" => target}

  defp request(method, path, bearer \\ @read, params \\ nil, opts \\ []) do
    body = if is_binary(params), do: params, else: if(params, do: Jason.encode!(params))

    conn = Plug.Test.conn(method, @base <> path, body)
    conn = %{conn | host: Keyword.get(opts, :host, "127.0.0.1"), remote_ip: Keyword.get(opts, :remote_ip, {127, 0, 0, 1})}
    conn = if body, do: put_req_header(conn, "content-type", "application/json"), else: conn
    conn = if bearer, do: put_req_header(conn, "authorization", "Bearer " <> bearer), else: conn
    conn = Endpoint.call(conn, Endpoint.init([]))
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp receipt(id) do
    eventually(fn ->
      case request(:get, "/operations/#{id}") do
        {_, %{"status" => "pending"}} -> nil
        {200, receipt} -> receipt
      end
    end)
  end

  defp running(server, issue, attempt) do
    {:ok, pid} =
      Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fn ->
        receive do
          :finish -> :ok
        end
      end)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

    entry = %{
      issue: %Issue{id: issue, identifier: "FIX-1", state: "In Progress"},
      identifier: "FIX-1",
      pid: pid,
      ref: make_ref(),
      started_at: DateTime.utc_now(),
      attempt_id: attempt,
      scope_id: OperatorScope.observation_id(),
      session_id: nil,
      codex_app_server_pid: nil,
      codex_input_tokens: 0,
      codex_output_tokens: 0,
      codex_total_tokens: 0,
      last_codex_timestamp: nil,
      last_codex_message: "private-workpad",
      last_codex_event: nil
    }

    :sys.replace_state(server, &%{&1 | running: Map.put(&1.running, issue, entry)})
    entry
  end

  defp fixture_issue do
    %{
      id: "fixture-one",
      identifier: "FIX-1",
      revision: "revision-one",
      workpad: "private-workpad",
      host_receipt_required: true,
      verification: %{"status" => "failed", "output" => "verification-command-output"}
    }
  end

  defp eventually(fun, attempts \\ 200)
  defp eventually(_fun, 0), do: flunk("timed out waiting for operator state")

  defp eventually(fun, attempts) do
    case fun.() do
      nil ->
        Process.sleep(10)
        eventually(fun, attempts - 1)

      result ->
        result
    end
  end
end
