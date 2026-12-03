defmodule SymphonyElixir.OrchestratorProjectVerificationTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{OperatorScope, OperatorState, PathSafety, ProjectVerification}
  alias SymphonyElixir.{RunHistory, VerificationCommand, WorkflowReporting}

  @issue_id "verification-issue"
  @issue %Issue{id: @issue_id, identifier: "ENG-42", title: "Verify sample", state: "Todo"}
  @root "coordinator"
  @turn "bound-turn"
  @port "bound-port"
  @private_arg "private-verification-argument"
  @reporting %{
    "version" => 1,
    "stages" => [
      %{"id" => "plan", "label" => "Plan", "team" => ["auditor"]},
      %{"id" => "qa", "label" => "QA", "team" => ["auditor"]}
    ],
    "roles" => [
      %{"id" => "auditor", "label" => "Auditor", "group" => "Assurance", "color" => "violet", "description" => "Check the plan", "output" => "Audit"}
    ]
  }

  setup do
    {:ok, temp} = PathSafety.canonicalize(System.tmp_dir!())
    root = Path.join(temp, "symphony-verification-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    repo = Path.join(root, "product")
    workspace = Path.join(repo, ".ai/worktrees/verify")
    artifact = Path.join(repo, ".ai/work/verify")
    state_root = Path.join(root, "state")
    private_state = Path.join(state_root, ".symphony")
    File.mkdir_p!(workspace)
    File.mkdir_p!(artifact)
    File.mkdir_p!(private_state)
    Enum.each([state_root, private_state], &File.chmod!(&1, 0o700))
    source = Path.join(workspace, "product.txt")
    File.write!(source, "current source")
    git(workspace, ["init", "-q"])
    git(workspace, ["add", "product.txt"])
    git(workspace, ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "Seed"])

    registration = %{
      "issue_id" => @issue.id,
      "identifier" => @issue.identifier,
      "workflow_id" => "fixture-workflow",
      "workspace" => workspace,
      "artifact_folder" => artifact
    }

    helper = Path.join(root, "registration.py")
    response = Jason.encode!(Jason.encode!(registration))
    File.write!(helper, "import sys\nassert sys.argv[1] == 'inspect'\nprint(#{response})\n")

    for name <- ~w(symphony_verify.py symphony_verify_source.py) do
      File.cp!(Path.expand("../../../scripts/#{name}", __DIR__), Path.join(root, name))
    end

    check = Path.join(root, "product_check.py")
    write_check(check)

    steps =
      for {kind, label} <- [{"prepare", "Prepare test fixture"}, {"check", "Check product"}] do
        %{"kind" => kind, "label" => label, "argv" => ["python3", "-B", check, kind, @private_arg]}
      end

    profile = %{
      "id" => "verification-fixture",
      "name" => "Verification fixture",
      "linear_project" => "test-board",
      "repository" => repo,
      "repository_key" => "product",
      "origin" => repo,
      "base_branch" => "main",
      "state_root" => state_root,
      "helper" => helper,
      "automatic_verification" => %{"stage" => "qa", "steps" => steps}
    }

    assert ProjectVerification.configured?(profile, "qa")

    endpoint = "http://127.0.0.1:9/graphql"
    identity = profile |> Map.take(~w(id linear_project repository repository_key origin)) |> Map.put("tracker_endpoint", endpoint)
    :ok = OperatorState.save(Path.join(state_root, "identity.json"), identity)

    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory", workspace_root: state_root)
    work = :sys.get_state(WorkflowStore)
    on_exit(fn -> :sys.replace_state(WorkflowStore, fn _ -> work end) end)
    path = Path.join(state_root, "operator.json")
    :ok = OperatorState.save(path, %{OperatorState.default() | paused: true})

    supervisor = start_supervised!({Task.Supervisor, name: __MODULE__.Tasks})
    options = [name: __MODULE__.Runtime, task_supervisor: supervisor, operator_state_path: path]
    server = start_supervised!({Orchestrator, options})

    :sys.replace_state(WorkflowStore, fn state ->
      tracker = %{state.settings.tracker | kind: "linear", project_slug: profile["linear_project"], endpoint: endpoint}
      workflow = %{state.workflow | config: Map.put(state.workflow.config, "workflow_reporting", @reporting)}
      %{state | settings: %{state.settings | tracker: tracker, project: profile}, workflow: workflow}
    end)

    {:ok, %{id: scope}} = OperatorScope.current()
    {:ok, definition} = WorkflowReporting.definition(@reporting)
    attempt = WorkflowReporting.id()
    history = Path.join(root, "history")
    start_supervised!({RunHistory, path: history})
    binding = registration |> Map.drop(["artifact_folder"]) |> Map.merge(%{"attempt_id" => attempt, "project_id" => profile["id"], "definition_id" => "fixture-definition"})
    owner = self()
    app_port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])

    entry = %{
      attempt_id: attempt,
      scope_id: scope,
      binding: binding,
      definition: definition,
      workflow: nil,
      worker_settings: [settings: Config.settings!()],
      worker_host: nil,
      pid: owner,
      ref: make_ref(),
      issue: @issue,
      identifier: @issue.identifier,
      started_at: DateTime.utc_now(),
      session_id: nil,
      codex_app_server_pid: nil,
      codex_input_tokens: 0,
      codex_output_tokens: 0,
      codex_total_tokens: 0,
      last_codex_timestamp: nil,
      last_codex_message: nil,
      last_codex_event: nil
    }

    :sys.replace_state(server, &%{&1 | hold_for_review: true, running: %{@issue.id => entry}})
    assert {:ok, ^attempt} = RunHistory.start_run(@issue, attempt_id: attempt, scope_id: scope)
    assert {:ok, nil} = Orchestrator.observe(server, @issue.id, attempt, {:root, %{"project" => profile, "delivery" => registration}, workspace, @port, @root, true, true, app_port})
    assert :ok = Orchestrator.observe(server, @issue.id, attempt, {:turn, @port, @root, @turn})

    %{
      server: server,
      attempt: attempt,
      scope: scope,
      fixture: root,
      source: source,
      port: app_port,
      state_path: path,
      history: history
    }
  end

  test "QA starts once, a blocked check requires an acknowledged positive choice, and changed source invalidates completion", ctx do
    assert {:ok, %{"occurrence_id" => plan} = entered} = report(ctx, enter("plan"))
    assert map_size(entered) == 1
    assert {:ok, _} = report(ctx, finish(plan, "completed"))
    assert {:error, :invalid_report} = report(ctx, Map.put(enter("qa"), "argv", ["echo", "untrusted"]))
    assert invocations(ctx) == []

    request = begin_report(ctx, enter("qa"))
    snapshot = Orchestrator.snapshot(ctx.server, 1_000)
    assert [%{workflow: %{current_occurrence_id: occurrence, verification: %{status: "running"}}}] = snapshot.running
    assert :gen_server.wait_response(request, 0) == :timeout
    assert {:error, :stage_already_open} = report(ctx, enter("qa"))
    assert {:error, :verification_in_progress} = report(ctx, finish(occurrence, "completed"))
    assert {:error, :verification_in_progress} = report(ctx, ask(occurrence))
    assert {:error, :stale_attempt} = Task.await(Task.async(fn -> report(ctx, enter("qa")) end))
    wait_for_verification_start(ctx, request)
    File.touch!(Path.join(ctx.fixture, "release"))

    assert {:reply, {:ok, %{"occurrence_id" => ^occurrence, "verification" => blocked}}} = :gen_server.receive_response(request, 5_000)
    assert %{"status" => "blocked", "code" => "preparation_failed", "step" => "Prepare test fixture"} = blocked
    refute Jason.encode!(blocked) =~ @private_arg
    assert invocations(ctx) == ["prepare"]
    assert {:error, :verification_owner_reply_required} = report(ctx, retry(occurrence))
    assert {:error, :verification_owner_reply_required} = report(ctx, finish(occurrence, "blocked"))
    for outcome <- ~w(completed failed skipped), do: assert({:error, :verification_required} = report(ctx, finish(occurrence, outcome)))

    File.touch!(Path.join(ctx.fixture, "ready"))
    receipt = choose(ctx, occurrence, "1")
    assert {:error, :verification_owner_reply_required} = report(ctx, retry(occurrence))
    acknowledge(ctx, receipt)
    assert {:ok, %{"occurrence_id" => ^occurrence, "verification" => %{"status" => "passed"}}} = report(ctx, retry(occurrence))
    assert invocations(ctx) == ["prepare", "prepare", "check"]

    File.write!(ctx.source, "changed after host passed")
    assert {:error, :verification_stale} = report(ctx, finish(occurrence, "completed"))
    assert [%{workflow: %{current_occurrence_id: ^occurrence, verification: %{status: "blocked"}}}] = Orchestrator.snapshot(ctx.server, 1_000).running
    assert {:error, :verification_owner_reply_required} = report(ctx, finish(occurrence, "blocked"))
    acknowledge(ctx, choose(ctx, occurrence, "1", "Start a fresh QA check"))
    assert {:ok, _} = report(ctx, Map.put(finish(occurrence, "blocked"), "reason", "Untrusted explanation"))
    assert [%{workflow: %{occurrences: occurrences}}] = Orchestrator.snapshot(ctx.server, 1_000).running
    assert %{outcome: "blocked", reason: "The passing host receipt no longer matches the current QA source or policy."} = List.last(occurrences)

    assert {:ok, %{"occurrence_id" => fresh, "verification" => %{"status" => "passed"}}} = report(ctx, enter("qa"))
    assert fresh != occurrence
    assert {:error, :verification_required} = report(ctx, finish(fresh, "skipped"))
    assert {:ok, %{"outcome" => "completed"}} = report(ctx, finish(fresh, "completed"))
    assert invocations(ctx) == ["prepare", "prepare", "check", "prepare", "check"]

    File.touch!(Path.join(ctx.fixture, "fail-check"))
    assert {:ok, %{"occurrence_id" => failed, "verification" => %{"status" => "failed"}}} = report(ctx, enter("qa"))
    assert {:error, :verification_required} = report(ctx, finish(failed, "completed"))
    assert {:ok, _} = report(ctx, Map.put(finish(failed, "failed"), "reason", "Untrusted explanation"))
    assert [%{workflow: %{occurrences: occurrences}}] = Orchestrator.snapshot(ctx.server, 1_000).running
    assert %{id: ^failed, outcome: "failed", reason: "Check product exited with code 1."} = List.last(occurrences)

    assert %{events: events} = RunHistory.events(ctx.attempt)
    assert Enum.any?(events, &(&1.title == "Automatic verification started"))
    assert Enum.any?(events, &(&1.title == "Automatic verification blocked" and &1.text =~ "Prepare test fixture" and &1.text =~ occurrence))
    refute Jason.encode!(events) =~ @private_arg
  end

  test "acknowledging Hold saves a blocked QA occurrence and prevents fresh host calls", ctx do
    File.touch!(Path.join(ctx.fixture, "release"))
    assert {:ok, %{"occurrence_id" => occurrence, "verification" => %{"status" => "blocked"}}} = report(ctx, enter("qa"))
    hold = choose(ctx, occurrence, "2")
    assert {:error, :verification_owner_reply_required} = report(ctx, retry(occurrence))
    assert %{"verification" => %{"status" => "blocked", "occurrence_id" => ^occurrence}} = acknowledge(ctx, hold)
    assert {:error, :verification_owner_held} = report(ctx, retry(occurrence))
    assert {:error, :verification_owner_held} = report(ctx, enter("qa"))
    assert [%{workflow: %{current_occurrence_id: nil, occurrences: [blocked]}}] = Orchestrator.snapshot(ctx.server, 1_000).running
    assert %{id: ^occurrence, outcome: "blocked", reason: "Prepare test fixture exited with code 1."} = blocked
    assert {:ok, %{holds: %{@issue_id => %{"reason" => "awaiting_review"}}}} = OperatorState.load(ctx.state_path)

    assert {:ok, %{"occurrence_id" => plan}} = report(ctx, enter("plan"))
    assert {:error, :issue_held} = report(ctx, ask(plan))
    assert {:ok, _} = report(ctx, finish(plan, "completed"))
    assert {:error, :verification_owner_held} = report(ctx, enter("qa"))
    assert invocations(ctx) == ["prepare"]
    assert {:ok, :interrupted} = Orchestrator.observe(ctx.server, @issue.id, ctx.attempt, {:finished, :completed, DateTime.utc_now()})

    assert :ok = RunHistory.finish(ctx.attempt, :interrupted)
    stop_supervised!(RunHistory)
    start_supervised!({RunHistory, path: ctx.history})
    assert %{sessions: [%{workflow: %{occurrences: [^blocked, _]}}]} = RunHistory.sessions(@issue.identifier)
  end

  test "an unresolved owner receipt prevents a fresh QA launch, and port loss cancels running host work", ctx do
    assert {:ok, %{"occurrence_id" => plan}} = report(ctx, enter("plan"))
    written = %{ask(plan) | "question" => "Is the host ready to retry automatic verification?"}
    assert {:ok, :defer} = report(ctx, Map.put(written, "purpose", "automatic_verification"))
    receipt = submit(ctx, "2")
    assert {:ok, _} = report(ctx, finish(plan, "completed"))
    assert {:error, :verification_owner_reply_required} = report(ctx, enter("qa"))
    assert invocations(ctx) == []
    refute Map.has_key?(acknowledge(ctx, receipt), "verification")
    assert {:ok, %{holds: %{}}} = OperatorState.load(ctx.state_path)

    request = begin_report(ctx, enter("qa"))
    wait_for_verification_start(ctx, request)
    pid = active_verifier_pid(ctx)

    :sys.replace_state(ctx.server, fn state ->
      entry = state.running[@issue_id]
      stalled = %{last_codex_timestamp: DateTime.add(DateTime.utc_now(), -60), stall_timeout_ms: 1}
      put_in(state.running[@issue_id], Map.merge(entry, stalled))
    end)

    send(ctx.server, :run_poll_cycle)
    assert [%{workflow: %{verification: %{status: "running"}}}] = Orchestrator.snapshot(ctx.server, 5_000).running

    Port.close(ctx.port)
    assert :ok = Orchestrator.observe(ctx.server, @issue.id, ctx.attempt, {:port_loss, @port, @root, @turn, :fixture})
    assert {:reply, {:error, reason}} = :gen_server.receive_response(request, 5_000)
    assert reason in [:verification_interrupted, :expired_coordinator_call]
    wait_until(fn -> not process_alive?(pid) end)
    assert invocations(ctx) == ["prepare"]
    assert {:ok, :interrupted} = Orchestrator.observe(ctx.server, @issue.id, ctx.attempt, {:finished, :completed, DateTime.utc_now()})
  end

  test "stopping the exact attempt cancels the host process and retains the operator hold", ctx do
    worker =
      spawn(fn ->
        receive do
          :verify ->
            begin_report(ctx, enter("qa"))
            Process.sleep(:infinity)
        end
      end)

    on_exit(fn -> if Process.alive?(worker), do: Process.exit(worker, :kill) end)
    monitor = Process.monitor(worker)
    assert Port.connect(ctx.port, worker)
    Process.unlink(ctx.port)

    :sys.replace_state(ctx.server, fn state ->
      entry = state.running[@issue_id]
      put_in(state.running[@issue_id], %{entry | pid: worker, ref: Process.monitor(worker)})
    end)

    send(worker, :verify)
    wait_until(fn -> is_binary(active_verifier_pid(ctx)) end)
    pid = active_verifier_pid(ctx)
    target = %{"id" => @issue_id, "attempt_id" => ctx.attempt, "expected_scope" => ctx.scope}
    assert {:ok, %{paused: true}} = Orchestrator.operator_control(ctx.server, :stop, target)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}
    wait_until(fn -> not process_alive?(pid) end)
    assert %{running: [], retrying: []} = Orchestrator.snapshot(ctx.server, 1_000)
    assert {:ok, %{holds: %{@issue_id => %{"reason" => "Stopped by operator"}}}} = OperatorState.load(ctx.state_path)
    assert invocations(ctx) == ["prepare"]
  end

  test "an existing host lock yields a typed blocker without running another command", ctx do
    parent = self()

    locked =
      Task.async(fn ->
        VerificationCommand.with_lock(Path.dirname(ctx.state_path), fn ->
          send(parent, :locked)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :locked
    assert {:ok, %{"occurrence_id" => occurrence, "verification" => blocked}} = report(ctx, enter("qa"))
    assert %{"status" => "blocked", "code" => "verification_busy", "retry_allowed" => true} = blocked
    assert blocked["reason"] =~ "host check already owns this profile"
    assert invocations(ctx) == []
    acknowledge(ctx, choose(ctx, occurrence, "1"))

    send(locked.pid, :release)
    assert :ok = Task.await(locked)
    File.touch!(Path.join(ctx.fixture, "release"))
    File.touch!(Path.join(ctx.fixture, "ready"))
    assert {:ok, %{"occurrence_id" => ^occurrence, "verification" => %{"status" => "passed"}}} = report(ctx, retry(occurrence))
    assert invocations(ctx) == ["prepare", "check"]
  end

  defp choose(ctx, occurrence, answer, ready_label \\ "Retry the checks") do
    assert {:ok, :defer} = report(ctx, ask(occurrence))
    assert {:ok, %{requests: %{@issue_id => request}}} = Orchestrator.operator_control(ctx.server, :request_list)
    assert request.question =~ "Is the host ready to retry automatic verification?"
    assert Enum.map(request.options, & &1.label) == [ready_label, "Keep the issue on hold"]
    submit(ctx, answer)
  end

  defp submit(ctx, answer) do
    assert {:ok, %{requests: %{@issue_id => request}}} = Orchestrator.operator_control(ctx.server, :request_list)
    assert {:ok, _} = Orchestrator.operator_control(ctx.server, :request_reply, %{"expected_scope" => ctx.scope, "address" => request.address, "answer" => answer, "source" => "browser"})
    assert_receive {:symphony_owner_reply, @port, @turn, _call, result}
    result
  end

  defp acknowledge(ctx, reply) do
    assert {:ok, ack} = report(ctx, %{"type" => "answer_ack", "handle" => reply["handle"], "receipt_id" => reply["receipt"]["id"]})
    ack
  end

  defp enter(stage), do: %{"type" => "stage_enter", "stage" => stage}
  defp retry(id), do: %{"type" => "verification_retry", "occurrence_id" => id}
  defp finish(id, outcome), do: %{"type" => "stage_finish", "occurrence_id" => id, "outcome" => outcome}
  defp ask(id), do: %{"type" => "owner_ask", "occurrence_id" => id, "kind" => "written", "question" => "Is the fixture ready?"}

  defp report(ctx, args), do: Orchestrator.observe(ctx.server, @issue.id, ctx.attempt, event(args))
  defp begin_report(ctx, args), do: Orchestrator.begin_observation(ctx.server, @issue.id, ctx.attempt, event(args))

  defp event(args) do
    call = %{"call_id" => WorkflowReporting.id(), "turn_id" => @turn, "rpc_id" => System.unique_integer([:positive])}
    {:report, @port, @root, @turn, call, args, System.monotonic_time(:millisecond) + 15_000}
  end

  defp write_check(path) do
    File.write!(path, """
    import os
    import sys
    import time
    from pathlib import Path

    root = Path(__file__).parent
    step = sys.argv[1]
    with (root / "invocations").open("a") as stream:
        stream.write(step + "\\n")
    if step == "prepare":
        (root / "active-pid").write_text(str(os.getpid()))
        while not (root / "release").exists():
            time.sleep(0.02)
        sys.exit(int(not (root / "ready").exists()))
    print(sys.argv[2])
    sys.exit(int((root / "fail-check").exists()))
    """)
  end

  defp invocations(ctx) do
    case File.read(Path.join(ctx.fixture, "invocations")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp process_alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))

  defp active_verifier_pid(ctx) do
    with {:ok, text} <- File.read(Path.join(ctx.fixture, "active-pid")),
         {pid, ""} when pid > 0 <- Integer.parse(text) do
      text
    else
      _ -> nil
    end
  end

  defp wait_for_verification_start(ctx, request) do
    wait_until(fn ->
      case :gen_server.wait_response(request, 0) do
        :timeout -> is_binary(active_verifier_pid(ctx))
        result -> flunk("Host verification finished before the fixture started: #{inspect(result)}")
      end
    end)
  end

  defp git(directory, args), do: assert({_, 0} = System.cmd("git", args, cd: directory, stderr_to_stdout: true))

  defp wait_until(check, attempts \\ 200)
  defp wait_until(_check, 0), do: flunk("Timed out waiting for the verification process")

  defp wait_until(check, attempts) do
    if not check.() do
      Process.sleep(20)
      wait_until(check, attempts - 1)
    end
  end
end
