defmodule SymphonyElixir.OperatorVerificationTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{OperatorBoard, OperatorOperations, OperatorScope, OperatorState, OperatorVerification}

  defmodule CheckpointFixture do
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(fixture), do: fixture

    @impl true
    def call(conn, fixture) do
      {:ok, body, conn} = read_body(conn)
      query = Jason.decode!(body)["query"]
      auth = get_req_header(conn, "authorization")
      {status, response} = Agent.get_and_update(fixture, &reply(&1, query, auth))
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(response))
    end

    defp reply(%{fail: true} = state, _query, _auth), do: {{503, %{}}, state}

    defp reply(state, "query SymphonyOperatorIssue" <> _, auth) do
      if state.credentials == [], do: state.rotate.()
      response = %{"data" => %{"issue" => state.issue}}
      {{200, response}, %{state | credentials: state.credentials ++ [auth]}}
    end

    defp reply(state, "mutation SymphonyOperatorResume" <> _, auth) do
      issue = %{state.issue | "state" => %{"id" => "todo", "name" => "Todo", "type" => "unstarted"}, "updatedAt" => "after-mutation"}
      response = %{"data" => %{"issueUpdate" => %{"success" => true}}}
      {{200, response}, %{state | issue: issue, credentials: state.credentials ++ [auth]}}
    end

    defp reply(state, _query, _auth), do: {{200, %{"data" => %{"issues" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}}}}}, state}
  end

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-verification-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspaces/DEMO-177")
    File.mkdir_p!(Path.join(workspace, "scripts"))
    git(root, ["init", "-q"])
    git(root, ["remote", "add", "origin", "https://example.invalid/inventory.git"])
    git(workspace, ["init", "-q"])
    git(workspace, ["remote", "add", "origin", "https://example.invalid/inventory.git"])
    File.write!(Path.join(workspace, ".gitignore"), ".cache/\n")
    File.write!(Path.join(workspace, "scripts/workspace.mjs"), "console.log('E2E fixture completed');\n")
    git(workspace, ["add", "."])
    git(workspace, ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "Fixture"])
    workflow = Path.join(root, "WORKFLOW.md")
    write_workflow_file!(workflow, tracker_endpoint: "http://127.0.0.1:9/graphql", workspace_root: Path.join(root, "workspaces"))
    Workflow.set_workflow_file_path(workflow)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, workspace: workspace}
  end

  test "fixed host command creates a receipt bound to the complete source", %{workspace: workspace} do
    assert {:ok, before} = OperatorVerification.fingerprint(workspace)
    assert {:ok, result} = OperatorVerification.run("DEMO-177")
    assert result["status"] == "passed"
    assert result["source_sha256"] == before
    assert result["output"] =~ "E2E fixture completed"
    assert OperatorVerification.receipt("DEMO-177") == result
    File.write!(Path.join(workspace, "new-source.txt"), "changed after verification")
    assert OperatorVerification.receipt("DEMO-177")["status"] == "stale"
  end

  test "failed and changing checks cannot produce passing receipts", %{workspace: workspace} do
    assert {:ok, %{"status" => "failed"}} =
             OperatorVerification.run("DEMO-177", runner: fn _, _, _ -> {"check failed", 1} end)

    assert {:ok, %{"status" => "stale"}} =
             OperatorVerification.run("DEMO-177",
               runner: fn _, _, _ ->
                 File.write!(Path.join(workspace, "changed.txt"), "changed during test")
                 {"test passed against an earlier source", 0}
               end
             )
  end

  test "return to Todo requires the same workpad and a current host pass", %{workspace: workspace} do
    raw = parked_chromium_issue()
    item = OperatorBoard.work_item(raw)
    previous = :sys.get_state(Orchestrator).operator
    :sys.replace_state(Orchestrator, &%{&1 | operator: %{previous | paused: true}})
    on_exit(fn -> :sys.replace_state(Orchestrator, &%{&1 | operator: previous}) end)
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end, checkpoint_query: issue_query(raw)})
    eventually(fn -> OperatorBoard.snapshot().updated_at end)
    note = "The host Chromium check passed."

    assert {:error, _} = OperatorBoard.resume(item, note, issue_query(raw))
    refute_received :return_to_todo
    assert {:ok, %{"status" => "passed"}} = OperatorVerification.run(item)

    changed = put_in(raw, ["comments", "nodes"], [%{"body" => "## Symphony Workpad\nA new blocker", "updatedAt" => "new"}])
    assert {:error, _} = OperatorBoard.resume(item, note, issue_query(changed))
    refute_received :return_to_todo

    dirty_file = Path.join(workspace, "new-source.txt")
    File.write!(dirty_file, "Changed after the test")
    assert {:error, _} = OperatorBoard.resume(item, note, issue_query(raw))
    refute_received :return_to_todo

    File.rm!(dirty_file)
    dependency = %{"type" => "blocks", "issue" => %{"id" => "blocked", "identifier" => "DEMO-176", "state" => %{"name" => "Todo"}}}
    blocked = put_in(raw, ["inverseRelations", "nodes"], [dependency])
    assert {:error, :dependencies_unresolved} = OperatorBoard.resume(item, note, issue_query(blocked))
    refute_received :return_to_todo

    other_scope = put_in(raw, ["project", "slugId"], "other-project")
    assert {:error, :resume_rejected_refresh_and_check_scope} = OperatorBoard.resume(item, note, issue_query(other_scope))
    refute_received :return_to_todo

    assert {:error, :dependencies_unresolved} = OperatorBoard.resume(item, note, issue_query(Map.delete(raw, "inverseRelations")))
    assert {:error, :stale_target} = OperatorBoard.resume_target(item.id, "outdated", note)
    assert {:error, :not_found} = OperatorBoard.resume_target("unknown", item.revision, note)
    assert {:error, :review_hold_changed} = OperatorBoard.requeue_review(item, "invalid-hold", String.duplicate("a", 8_001))
    refute_received :return_to_todo

    unsupported_hold = %{"reason" => "awaiting_owner_reply", "identifier" => item.identifier}
    :sys.replace_state(Orchestrator, &put_in(&1.operator.holds[item.id], unsupported_hold))
    assert {:error, :resume_rejected_refresh_and_check_scope} = OperatorBoard.resume_target(item.id, item.revision, note)
    refute_received :return_to_todo

    stop_hold = %{"reason" => "Stopped by operator", "identifier" => item.identifier, "stopped_at" => "stopped"}
    :sys.replace_state(Orchestrator, &put_in(&1.operator.holds[item.id], stop_hold))
    assert {:error, :owner_request_open} = OperatorBoard.resume(%{item | decision: %{id: "open"}}, note, issue_query(raw))
    refute_received :return_to_todo

    enable_operator_receipts()
    {:ok, scope} = OperatorScope.current()

    assert {:ok, %{"status" => "pending"}} =
             OperatorOperations.submit(
               %{
                 "operation_id" => "verified-recovery",
                 "scope" => scope.id,
                 "action" => "return_to_todo",
                 "target" => %{"issue_id" => item.id, "revision" => item.revision, "note" => note}
               },
               Orchestrator
             )

    assert %{"status" => "rejected", "code" => "legacy_hold_requires_review", "next_action" => "review_hold_in_dashboard"} =
             completed_receipt("verified-recovery")

    refute_received :return_to_todo
    assert :ok = OperatorBoard.resume_target(item.id, item.revision, note)
    assert Orchestrator.snapshot().operator.instructions[item.id] == note
    refute Map.has_key?(Orchestrator.snapshot().operator.holds, item.id)
    assert_received :return_to_todo
  end

  test "legacy Todo recovery keeps the captured tracker credential through the provider write and confirmation", context do
    raw = parked_chromium_issue()
    source = "## Symphony Workpad\n- Stage: BLOCKED at local check\n\n### Blocker\nWait for approval"
    raw = put_in(raw["comments"]["nodes"], [%{"id" => "workpad", "body" => source, "updatedAt" => "checkpoint"}])
    fixture = start_supervised!({Agent, fn -> %{issue: raw, credentials: [], rotate: nil, fail: false} end})
    listener = start_supervised!({Bandit, plug: {CheckpointFixture, fixture}, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {_address, port}} = ThousandIsland.listener_info(listener)
    workflow = Workflow.workflow_file_path()
    settings = [tracker_endpoint: "http://127.0.0.1:#{port}/graphql", workspace_root: Path.join(context.root, "workspaces")]
    write_workflow_file!(workflow, Keyword.put(settings, :tracker_api_token, "fixture-token-before"))
    rotate = fn -> write_workflow_file!(workflow, Keyword.put(settings, :tracker_api_token, "fixture-token-after")) end
    Agent.update(fixture, &%{&1 | rotate: rotate})
    item = OperatorBoard.work_item(raw)
    pause_scheduler()
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end})
    eventually(fn -> OperatorBoard.snapshot().updated_at end)
    {:ok, scope} = OperatorScope.current()
    hold = %{"identifier" => item.identifier, "reason" => "Stopped by operator", "stopped_at" => "2026-11-19T01:00:00Z"}
    :sys.replace_state(Orchestrator, &%{&1 | operator: OperatorState.stop(&1.operator, scope.id, item.id, hold)})

    assert {:error, :scope_unavailable} = OperatorBoard.resume_target(item.id, item.revision, "Checked", {:api, "wrong-scope"})
    assert :ok = OperatorBoard.resume_target(item.id, item.revision, "Checked", {:api, scope.id})
    assert Config.settings!().tracker.api_key == "fixture-token-after"
    refute Map.has_key?(Orchestrator.snapshot().operator.holds, item.id)
    assert Agent.get(fixture, & &1.credentials) == List.duplicate(["fixture-token-before"], 3)

    Agent.update(fixture, &%{&1 | fail: true})

    assert {:error, :verification_busy_or_board_unavailable} =
             OperatorBoard.verify_checkpoint(item.id, item.revision, :await, scope.id)
  end

  test "exact verification rejects stale or unreadable tracker evidence and returns the fixed result", %{workspace: workspace} do
    raw = parked_chromium_issue()
    item = OperatorBoard.work_item(raw)
    fixture = start_supervised!({Agent, fn -> raw end})

    query = fn _, _ ->
      case Agent.get(fixture, & &1) do
        :unavailable -> {:error, :tracker_unavailable}
        issue -> {:ok, %{"data" => %{"issue" => issue}}}
      end
    end

    pause_scheduler()
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end, checkpoint_query: query})
    eventually(fn -> OperatorBoard.snapshot().updated_at end)
    assert {:error, :scope_unavailable} = OperatorBoard.verify_checkpoint(item.id, item.revision, :await, "wrong-scope")
    assert {:error, :scope_unavailable} = OperatorBoard.scoped_continue_intake(Orchestrator, "wrong-scope")
    assert {:error, :stale_target} = OperatorBoard.verify_checkpoint(item.id, "old", :await)

    Agent.update(fixture, fn _ -> %{raw | "updatedAt" => "new"} end)
    assert {:error, :stale_target} = OperatorBoard.verify_checkpoint(item.id, item.revision, :await)

    Agent.update(fixture, fn _ -> :unavailable end)
    assert {:error, :verification_busy_or_board_unavailable} = OperatorBoard.verify_checkpoint(item.id, item.revision, :await)

    config = :sys.get_state(WorkflowStore)

    :sys.replace_state(WorkflowStore, fn state ->
      tracker = %{state.settings.tracker | project_slug: nil}
      %{state | settings: %{state.settings | tracker: tracker}}
    end)

    assert {:error, :scope_unavailable} = OperatorBoard.verify_checkpoint(item.id, item.revision, :await)
    :sys.replace_state(WorkflowStore, fn _ -> config end)

    Agent.update(fixture, fn _ -> raw end)
    OperatorBoard.refresh()
    eventually(fn -> OperatorBoard.snapshot().updated_at end)
    assert {:ok, %{"status" => "passed"}} = OperatorBoard.verify_checkpoint(item.id, item.revision, :await)
    assert %{"status" => "passed"} = OperatorVerification.bound_receipt(item)
    File.write!(Path.join(workspace, "new.txt"), "changed")
    assert %{"status" => "stale"} = OperatorVerification.bound_receipt(item)
  end

  test "a scope change during a fixed check leaves only an interrupted receipt for its original project", context do
    raw = parked_chromium_issue()
    item = OperatorBoard.work_item(raw)
    config = :sys.get_state(WorkflowStore)
    {:ok, scope} = OperatorScope.current()
    pause_scheduler()
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end, checkpoint_query: issue_query(raw)})
    eventually(fn -> OperatorBoard.snapshot().updated_at end)

    for channel <- [:await, {:background, :browser}] do
      marker = Path.join(context.root, "check-started")
      release = Path.join(context.root, "finish-check")
      File.write!(Path.join(context.workspace, "scripts/workspace.mjs"), waiting_script(marker, release))
      check = launch_verification(item, scope.id, channel)

      try do
        eventually(fn -> File.exists?(marker) end)

        :sys.replace_state(WorkflowStore, fn state ->
          tracker = %{state.settings.tracker | project_slug: "another-project"}
          %{state | settings: %{state.settings | tracker: tracker}}
        end)

        assert {:ok, other} = OperatorScope.current()
        refute other.id == scope.id
        assert OperatorVerification.bound_receipt(item) == nil
        assert %{verifying: false, verification_error: nil} = OperatorBoard.snapshot_for(other.id)

        File.touch!(release)
        if check, do: assert({:error, :scope_unavailable} = Task.await(check))
        eventually(fn -> :sys.get_state(OperatorBoard).verification == nil end)
        assert %{verification_error: nil} = OperatorBoard.snapshot_for(other.id)
      after
        :sys.replace_state(WorkflowStore, fn _ -> config end)
        File.touch!(release)
      end

      assert %{"scope" => original, "status" => "interrupted"} = OperatorVerification.bound_receipt(item)
      assert original == scope.id
      File.rm!(marker)
      File.rm!(release)
      OperatorBoard.refresh()
      eventually(fn -> OperatorBoard.snapshot().updated_at end)
    end
  end

  defp launch_verification(item, scope, :await),
    do: Task.async(fn -> OperatorBoard.verify_checkpoint(item.id, item.revision, :await, scope) end)

  defp launch_verification(item, scope, {:background, :browser} = mode) do
    assert :ok = OperatorBoard.verify_checkpoint(item.id, item.revision, mode, scope)
    nil
  end

  defp waiting_script(marker, release) do
    """
    import fs from "node:fs";
    fs.writeFileSync(#{Jason.encode!(marker)}, "started");
    const deadline = Date.now() + 3000;
    while (Date.now() < deadline && !fs.existsSync(#{Jason.encode!(release)})) {
      await new Promise(resolve => setTimeout(resolve, 10));
    }
    """
  end

  test "the caller sees an interrupted verification if the project board stops before its reply" do
    raw = parked_chromium_issue()
    item = OperatorBoard.work_item(raw)
    pause_scheduler()
    parent = self()

    query = fn _, _ ->
      send(parent, {:verification_query, self()})

      receive do
        :finish -> {:error, :stopping}
      end
    end

    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end, checkpoint_query: query})
    eventually(fn -> OperatorBoard.snapshot().updated_at end)
    check = Task.async(fn -> OperatorBoard.verify_checkpoint(item.id, item.revision, :await) end)
    assert_receive {:verification_query, worker}
    :ok = stop_supervised(OperatorBoard)
    assert {:error, :verification_interrupted} = Task.await(check)
    send(worker, :finish)
  end

  test "API receipts distinguish a timeout, failed check, and source change", %{workspace: workspace} do
    raw = parked_chromium_issue()
    item = OperatorBoard.work_item(raw)
    pause_scheduler()
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end, checkpoint_query: issue_query(raw)})
    eventually(fn -> OperatorBoard.snapshot().updated_at end)
    enable_operator_receipts()
    {:ok, scope} = OperatorScope.current()
    script = Path.join(workspace, "scripts/workspace.mjs")

    scenarios = [
      {"verify-timeout", "process.exit(124);", "verification_timed_out", "refresh_and_inspect_target"},
      {"verify-failed", "process.exit(1);", "verification_failed", "refresh_and_inspect_target"},
      {"verify-stale", "import fs from 'node:fs'\nfs.writeFileSync('changed.txt', 'new source')", "verification_stale", "refresh_and_verify_source"}
    ]

    for {id, content, code, next} <- scenarios do
      File.write!(script, content)

      request = %{
        "operation_id" => id,
        "scope" => scope.id,
        "action" => "verify",
        "target" => %{"issue_id" => item.id, "revision" => item.revision}
      }

      assert {:ok, %{"status" => "pending"}} = OperatorOperations.submit(request, Orchestrator)

      assert %{"status" => "rejected", "code" => ^code, "next_action" => ^next} = completed_receipt(id)
    end
  end

  test "a broken current receipt cannot fall back to a previous raw receipt", %{root: root, workspace: workspace} do
    item = parked_chromium_issue() |> OperatorBoard.work_item()
    assert {:ok, source} = OperatorVerification.fingerprint(workspace)
    directory = Path.join([root, "workspaces", ".symphony", "verifications"])
    legacy_path = Path.join(directory, item.identifier <> ".json")
    assert :ok = OperatorState.save(legacy_path, %{"status" => "passed", "source_sha256" => source, "output" => "old"})
    assert %{"status" => "passed"} = OperatorVerification.receipt(item)
    assert :ok = OperatorState.save(Path.join(directory, item.id <> ".json"), %{"status" => "broken"})
    assert OperatorVerification.receipt(item) == nil
  end

  defp completed_receipt(id) do
    eventually(fn ->
      case OperatorOperations.get(id, Orchestrator) do
        {:ok, %{"status" => "pending"}} -> nil
        {:ok, receipt} -> receipt
      end
    end)
  end

  defp pause_scheduler do
    previous = :sys.get_state(Orchestrator).operator
    :sys.replace_state(Orchestrator, &%{&1 | operator: %{previous | paused: true}})
    on_exit(fn -> :sys.replace_state(Orchestrator, &%{&1 | operator: previous}) end)
  end

  defp enable_operator_receipts do
    Application.put_env(:symphony_elixir, :server_port_override, 0)
    System.put_env("SYMPHONY_OPERATOR_READ_TOKEN", "verification-fixture-read")
    System.put_env("SYMPHONY_OPERATOR_WRITE_TOKEN", "verification-fixture-write")
    :ok = HttpServer.consume_operator_credentials()
    on_exit(fn -> HttpServer.consume_operator_credentials() end)
    start_supervised!(OperatorOperations)
  end

  defp parked_chromium_issue do
    %{
      "id" => "parked-one",
      "identifier" => "DEMO-177",
      "title" => "Foundation",
      "updatedAt" => "revision",
      "project" => %{"slugId" => Config.settings!().tracker.project_slug},
      "state" => %{"id" => "backlog", "type" => "backlog", "name" => "Backlog"},
      "inverseRelations" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}},
      "team" => %{"states" => %{"nodes" => [%{"name" => "Todo", "id" => "todo"}]}},
      "comments" => %{
        "nodes" => [
          %{
            "id" => "workpad-one",
            "body" => "## Symphony Workpad\n- Stage: BLOCKED at E2E\n\n### Durable capability blocker\nMachPortRendezvousServer",
            "updatedAt" => "checkpoint"
          }
        ],
        "pageInfo" => %{"hasNextPage" => false}
      }
    }
  end

  defp issue_query(raw) do
    parent = self()
    changed = make_ref()

    fn
      "query SymphonyOperatorIssue" <> _, %{"id" => "parked-one"} ->
        actual =
          if Process.get(changed, false),
            do: %{raw | "state" => %{"id" => "todo", "name" => "Todo", "type" => "unstarted"}, "updatedAt" => "after-write"},
            else: raw

        {:ok, %{"data" => %{"issue" => actual}}}

      "mutation SymphonyOperatorResume" <> _, %{"id" => "parked-one", "state" => "todo"} ->
        Process.put(changed, true)
        send(parent, :return_to_todo)
        {:error, :response_lost_after_save}
    end
  end

  test "origin mismatch and missing command are refused", %{workspace: workspace} do
    git(workspace, ["remote", "set-url", "origin", "https://example.invalid/other.git"])
    assert {:error, :verification_workspace_or_origin_invalid} = OperatorVerification.run("DEMO-177")
    assert {:error, :verification_workspace_or_origin_invalid} = OperatorVerification.run("../escape")
    git(workspace, ["remote", "set-url", "origin", "https://example.invalid/inventory.git"])
    File.rm!(Path.join(workspace, "scripts/workspace.mjs"))
    assert {:error, :verification_workspace_or_origin_invalid} = OperatorVerification.run("DEMO-177")
    assert OperatorVerification.receipt("MISSING") == nil
  end

  test "receipt write failure never reports success", %{root: root} do
    directory = Path.join(root, "workspaces/.symphony")
    File.mkdir_p!(directory)
    File.write!(Path.join(directory, "verifications"), "not a directory")
    assert {:error, :verification_receipt_write_failed} = OperatorVerification.run("DEMO-177")
  end

  test "fingerprints cover deletions and symlink identity", %{workspace: workspace, root: root} do
    assert {:ok, before} = OperatorVerification.fingerprint(workspace)
    File.rm!(Path.join(workspace, "scripts/workspace.mjs"))
    File.ln_s!(Path.join(root, "missing-target"), Path.join(workspace, "linked"))
    assert {:ok, after_check} = OperatorVerification.fingerprint(workspace)
    refute before == after_check
    assert {:error, :source_fingerprint_unavailable} = OperatorVerification.fingerprint(root)
    assert OperatorVerification.receipt("DEMO-177") == nil
    path = Path.join(root, "workspaces/.symphony/verifications/DEMO-177.json")
    assert :ok = OperatorState.save(path, %{"status" => "passed"})
    assert OperatorVerification.receipt("DEMO-177") == nil
  end

  test "test process does not inherit tokens and is bounded", %{workspace: workspace} do
    previous = System.get_env("SYMPHONY_TEST_TOKEN")
    System.put_env("SYMPHONY_TEST_TOKEN", "fixture-secret")
    on_exit(fn -> restore_env("SYMPHONY_TEST_TOKEN", previous) end)

    assert {output, 0} =
             OperatorVerification.command("node", ["-e", "console.log(Boolean(process.env.SYMPHONY_TEST_TOKEN))"], cd: workspace)

    assert output =~ "false"

    assert {timeout, 124} =
             OperatorVerification.command("node", ["-e", "setTimeout(() => {}, 10000)"], cd: workspace, timeout: 30)

    assert timeout =~ "timed out"
  end

  test "a missing origin, unreadable source entry, or broken executable cannot yield a pass", %{workspace: workspace} do
    git(workspace, ["remote", "remove", "origin"])
    assert {:error, :verification_workspace_or_origin_invalid} = OperatorVerification.run("DEMO-177")
    # A tracked file can become a directory while a worker is editing it.
    entry = Path.join(workspace, "scripts/workspace.mjs")
    File.rm!(entry)
    File.mkdir!(entry)
    assert {:error, :source_fingerprint_unavailable} = OperatorVerification.fingerprint(workspace)
    binary = Path.join(workspace, "not-executable")
    File.write!(binary, "missing interpreter")
    File.chmod!(binary, 0o600)
    assert {"Host verification executable could not start.", 126} = OperatorVerification.command(binary, [], cd: workspace)
  end

  test "a verifier whose port closed before the deadline reports a bounded timeout", %{workspace: workspace} do
    sleep = System.find_executable("sleep")
    task = Task.async(fn -> OperatorVerification.command(sleep, ["2"], cd: workspace, timeout: 300) end)

    port =
      eventually(fn ->
        Enum.find(Port.list(), fn port -> Port.info(port, :connected) == {:connected, task.pid} end)
      end)

    assert Port.close(port)
    assert {text, 124} = Task.await(task)
    assert text =~ "timed out"
  end

  test "the board serializes verification against intake, ignores stale actions, and recovers after a supervisor exit", context do
    raw = parked_chromium_issue()
    item = OperatorBoard.work_item(raw)
    original = :sys.get_state(Orchestrator)
    on_exit(fn -> :sys.replace_state(Orchestrator, fn _ -> original end) end)
    :sys.replace_state(Orchestrator, &%{&1 | operator: %{&1.operator | paused: false}})
    board = start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end, checkpoint_query: issue_query(raw)})
    eventually(fn -> OperatorBoard.snapshot().updated_at end)
    assert {:error, :pause_intake_and_stop_active_runs_first} = OperatorBoard.verify(item.id)

    # Returning to Todo must stop before asking Linear while intake is active.
    assert {:error, :resume_rejected_refresh_and_check_scope} = OperatorBoard.resume(item, "retry", fn _, _ -> flunk("unexpected mutation") end)
    :sys.replace_state(Orchestrator, &%{&1 | operator: %{&1.operator | paused: true}})
    assert {:error, :resume_rejected_refresh_and_check_scope} = OperatorBoard.resume(item, "retry", issue_query(nil))

    marker = Path.join(context.root, "verification.started")
    release = Path.join(context.root, "verification.release")
    script = Path.join(context.workspace, "scripts/workspace.mjs")

    File.write!(script, waiting_script(marker, release))

    try do
      assert :ok = OperatorBoard.verify(item.id)
      eventually(fn -> File.exists?(marker) end)
      assert %{verifying: true, verifying_issue: id} = OperatorBoard.snapshot()
      assert id == item.id
      assert {:error, :verification_busy_or_board_unavailable} = OperatorBoard.verify(item.id)
      assert {:error, :verification_busy_or_board_unavailable} = OperatorBoard.continue_intake(Orchestrator)
      assert {:error, :verification_busy_or_board_unavailable} = OperatorBoard.resume(item, "retry", issue_query(raw))
      assert {:error, :verification_busy_or_board_unavailable} = OperatorBoard.requeue_review(item, "token", "retry")

      worker =
        Task.Supervisor.children(SymphonyElixir.TaskSupervisor)
        |> Enum.find(fn pid ->
          case Process.info(pid, :monitored_by) do
            {:monitored_by, monitors} -> board in monitors
            nil -> false
          end
        end)

      assert is_pid(worker)
      Process.exit(worker, :kill)
      eventually(fn -> OperatorBoard.snapshot().verification_error == item.id end)
      assert OperatorVerification.receipt(item)["status"] == "interrupted"
    after
      File.touch!(release)
    end

    assert :ok = OperatorBoard.verify(item.id)
    eventually(fn -> not OperatorBoard.snapshot().verifying end)
    assert OperatorBoard.snapshot().verification_error == nil
    assert %{"status" => "passed"} = OperatorVerification.receipt(item)
  end

  defp eventually(check, remaining \\ 300)
  defp eventually(_check, 0), do: flunk("timed out waiting for verifier")

  defp eventually(check, remaining) do
    case check.() do
      value when value in [nil, false] ->
        Process.sleep(10)
        eventually(check, remaining - 1)

      value ->
        value
    end
  end

  defp git(directory, args) do
    File.mkdir_p!(directory)
    {output, code} = System.cmd("git", ["-C", directory | args], stderr_to_stdout: true)
    assert code == 0, output
    output
  end
end
