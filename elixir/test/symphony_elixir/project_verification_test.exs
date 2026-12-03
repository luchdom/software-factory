defmodule SymphonyElixir.ProjectVerificationTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{OperatorScope, OperatorVerification, PathSafety}
  alias SymphonyElixir.{ProjectVerification, VerificationCommand, WorkflowStore}

  @issue %Issue{id: "verification-issue", identifier: "QA-1", state: "In Progress", title: "Verification fixture"}
  @attempt "attempt-one"
  @occurrence "occurrence-one"
  @helpers ~w(symphony_verify.py symphony_verify_source.py)
  @scripts Path.expand("../../../scripts", __DIR__)
  @endpoint "http://127.0.0.1:1/graphql"
  @secret_keys ~w(LINEAR_API_KEY CODEX_HOME SSH_AUTH_SOCK GITHUB_TOKEN NODE_OPTIONS)

  setup do
    {:ok, root} = PathSafety.canonicalize(Path.dirname(Workflow.workflow_file_path()))
    state = Path.join(root, "state")
    product = Path.join(root, "product")
    workspace = Path.join(product, ".ai/worktrees/fixture")
    artifacts = Path.join(product, ".ai/work/fixture")
    scripts = Path.join(root, "scripts")

    Enum.each([state, Path.join(state, ".symphony"), workspace, artifacts, scripts], &File.mkdir_p!/1)
    Enum.each([state, Path.join(state, ".symphony")], &File.chmod!(&1, 0o700))
    Enum.each(@helpers, fn name -> File.cp!(Path.join(@scripts, name), Path.join(scripts, name)) end)
    git(workspace, ["init", "-q"])
    File.write!(Path.join(workspace, ".gitignore"), "/.fixture/\n")
    File.mkdir_p!(Path.join(workspace, ".fixture"))
    File.write!(Path.join(workspace, "source.txt"), "original source\n")
    git(workspace, ["add", "."])
    git(workspace, ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "Verification fixture"])
    registration = registration(workspace, artifacts)
    helper = Path.join(scripts, "symphony_workspace.py")
    File.write!(helper, "print(#{inspect(Jason.encode!(registration))})\n")
    script = write_fixture_script(scripts, workspace)
    binding = Map.merge(registration, %{"project_id" => "verification-fixture", "attempt_id" => @attempt})

    previous = :sys.get_state(WorkflowStore)
    on_exit(fn -> :sys.replace_state(WorkflowStore, fn _ -> previous end) end)
    previous_env = Map.new(@secret_keys, &{&1, System.get_env(&1)})
    on_exit(fn -> Enum.each(previous_env, fn {key, value} -> restore_env(key, value) end) end)
    Enum.each(@secret_keys, &System.put_env(&1, "fixture-secret-must-not-be-inherited"))

    %{
      root: root,
      state: state,
      product: product,
      workspace: workspace,
      helper: helper,
      script: script,
      binding: binding
    }
  end

  test "automatic results follow fixed order, bind source and leave manual receipts separate", context do
    project = profile(context, [step(context, "prepare", "prepare"), step(context, "check", "check")])
    assert ProjectVerification.configured?(project, "qa")
    refute ProjectVerification.configured?(project, "review")
    refute ProjectVerification.configured?(nil, "qa")
    marker(context, "allow-prep", "")

    assert {:ok, %{"status" => "passed", "source_sha256" => source, "receipt_id" => id} = receipt} =
             verify(project, context)

    assert byte_size(source) == 64
    assert byte_size(id) == 64
    assert ProjectVerification.current?(project, @issue, context.binding, receipt)
    refute ProjectVerification.current?(project, @issue, context.binding, %{receipt | "source_sha256" => "changed"})
    refute ProjectVerification.current?(project, @issue, context.binding, %{"status" => "failed"})
    assert {:ok, ^receipt} = verify(project, context)
    assert trace(context) == "prepare\ncheck\n"

    assert %{"credentials" => [], "home" => home, "cwd" => workspace} = context |> fixture_file("environment.json") |> File.read!() |> Jason.decode!()
    refute workspace == context.workspace
    assert Path.relative_to(workspace, context.state) =~ ".symphony/host-verification/checkout-"
    assert home == Path.join(context.state, ".symphony/host-verification/home")
    refute Map.has_key?(receipt, "output")
    assert OperatorVerification.bound_receipt(@issue) == nil

    assert {:ok, %{"status" => "passed", "output" => "manual output\n"}} = OperatorVerification.run(@issue)
    assert OperatorVerification.bound_receipt(@issue)["status"] == "passed"
    assert {:ok, ^receipt} = verify(project, context)
    assert trace(context) == "prepare\ncheck\nmanual\n"

    File.write!(Path.join(context.workspace, "source.txt"), "edited after QA\n")
    refute ProjectVerification.current?(project, @issue, context.binding, receipt)
  end

  test "the host check observes the captured source through a temporary live workspace edit", context do
    project = profile(context, [step(context, "check", "read_snapshot")])
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> verify(project, context) end)
    live_source = Path.join(context.workspace, "source.txt")

    wait_for_file(fixture_file(context, "snapshot-ready"))
    File.write!(live_source, "transient worker edit\n")
    marker(context, "read-snapshot", "")
    wait_for_file(fixture_file(context, "checked-source"))
    assert File.read!(fixture_file(context, "checked-source")) == "original source\n"
    File.write!(live_source, "original source\n")
    marker(context, "complete-snapshot-check", "")

    assert {:ok, %{"status" => "passed"} = receipt} = Task.await(task, 10_000)
    assert ProjectVerification.current?(project, @issue, context.binding, receipt)
  end

  test "passed proof detects a worktree mode change and a staged mode-only change", context do
    project = profile(context, [step(context, "check", "check")])
    assert {:ok, %{"status" => "passed"} = receipt} = verify(project, context)
    assert {:ok, legacy_source} = OperatorVerification.fingerprint(context.workspace)
    source = Path.join(context.workspace, "source.txt")
    mode = File.stat!(source).mode

    File.chmod!(source, Bitwise.bor(mode, 0o100))
    assert {:ok, ^legacy_source} = OperatorVerification.fingerprint(context.workspace)
    refute ProjectVerification.current?(project, @issue, context.binding, receipt)
    File.chmod!(source, mode)
    assert ProjectVerification.current?(project, @issue, context.binding, receipt)

    git(context.workspace, ["update-index", "--chmod=+x", "source.txt"])
    assert {:ok, ^legacy_source} = OperatorVerification.fingerprint(context.workspace)
    refute ProjectVerification.current?(project, @issue, context.binding, receipt)
  end

  test "the private checkout owner isolates formatter rules above the captured project", context do
    project = profile(context, [step(context, "check", "editorconfig")])
    File.write!(Path.join(context.state, ".editorconfig"), "root = true\n[*]\nindent_size = 17\n")
    service = Path.join(context.workspace, "service")
    File.mkdir!(service)
    File.write!(Path.join(service, ".editorconfig"), "[*.cs]\nindent_size = 4\n")

    assert {:ok, %{"status" => "passed"}} = verify(project, context)
    config = context |> fixture_file("resolved-editorconfig") |> File.read!() |> Jason.decode!()
    assert config == %{"ancestor_boundary" => "root = true\n", "repository_config" => "[*.cs]\nindent_size = 4\n", "new_root_config" => false}
    refute File.exists?(Path.join(context.workspace, ".editorconfig"))
  end

  test "source changed outside the isolated check cannot retain passing proof", context do
    project = profile(context, [step(context, "check", "read_snapshot")])
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> verify(project, context) end)
    wait_for_file(fixture_file(context, "snapshot-ready"))
    File.write!(Path.join(context.workspace, "source.txt"), "durable worker edit\n")
    marker(context, "read-snapshot", "")
    marker(context, "complete-snapshot-check", "")

    assert {:ok, %{"status" => "blocked", "code" => "source_changed"} = blocked} = Task.await(task)
    refute ProjectVerification.retryable?(blocked)
  end

  test "registration changed while checking leaves an interrupted receipt", context do
    project = profile(context, [step(context, "check", "read_snapshot")])
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> verify(project, context) end)
    wait_for_file(fixture_file(context, "snapshot-ready"))
    File.write!(context.helper, "raise SystemExit(9)\n")
    marker(context, "read-snapshot", "")
    marker(context, "complete-snapshot-check", "")

    assert {:ok, %{"status" => "interrupted", "code" => "verification_binding_invalid"}} = Task.await(task)
  end

  test "an acknowledged approval can retry a definite prep blocker once", context do
    project = profile(context, [step(context, "prepare", "prepare"), step(context, "check", "check")])
    assert {:ok, %{"status" => "blocked", "code" => "preparation_failed", "step" => "prepare"} = blocked} = verify(project, context)
    assert ProjectVerification.retryable?(blocked)
    assert blocked["next_action"] =~ "prepare"
    refute Jason.encode!(blocked) =~ "fixture-secret"
    refute Jason.encode!(blocked) =~ "fake-private-argv"
    marker(context, "allow-prep", "")
    assert {:ok, ^blocked} = verify(project, context)
    assert {:error, :verification_retry_not_allowed} = verify(project, context, retry_id: "../unsafe")
    assert {:ok, %{"status" => "passed"} = passed} = verify(project, context, retry_id: "acknowledged-reply")
    assert {:ok, ^passed} = verify(project, context, retry_id: "acknowledged-reply")
    assert {:error, :verification_retry_not_allowed} = verify(project, context, retry_id: "another-reply")
    refute ProjectVerification.retryable?(passed)
    assert trace(context) == "prepare\nprepare\ncheck\n"
  end

  test "a check process that exits nonzero fails and source mutation cannot pass", context do
    failure = profile(context, [step(context, "check", "fail")])
    assert {:ok, %{"status" => "failed", "code" => "check_failed", "step" => "fail"} = receipt} = verify(failure, context)
    assert receipt["reason"] =~ "code 7"
    refute Jason.encode!(receipt) =~ "fixture-secret"
    assert {:error, :verification_retry_not_allowed} = verify(failure, context, retry_id: "confirmation")

    mutating = profile(context, [step(context, "check", "modify")])

    assert {:ok, %{"status" => "blocked", "code" => "source_changed"} = changed} =
             ProjectVerification.run(mutating, @issue, context.binding, "another-occurrence", @attempt)

    refute ProjectVerification.retryable?(changed)
    refute ProjectVerification.current?(mutating, @issue, context.binding, changed)
    assert File.read!(Path.join(context.workspace, "source.txt")) == "original source\n"
  end

  test "known host and test output becomes actionable public categories without raw diagnostics", context do
    cases = [
      {"registry", "blocked", "registry_unavailable", "DNS"},
      {"sdk", "blocked", "dotnet_sdk_unavailable", "global.json"},
      {"browser_missing", "blocked", "chromium_unavailable", "Playwright"},
      {"browser_launch", "blocked", "chromium_launch_failed", "Chromium"},
      {"loopback", "blocked", "loopback_unavailable", "ports"},
      {"assertion", "failed", "tests_failed", "test failures"}
    ]

    for {action, status, code, hint} <- cases do
      project = profile(context, [step(context, "check", action)])

      assert {:ok, %{"status" => ^status, "code" => ^code} = receipt} =
               ProjectVerification.run(project, @issue, context.binding, action, @attempt)

      assert receipt["next_action"] =~ hint
      assert ProjectVerification.retryable?(receipt) == (status == "blocked")
      refute Jason.encode!(receipt) =~ "private.example"
      refute Jason.encode!(receipt) =~ "fixture-secret"
    end
  end

  test "inconsistent lockfiles fail preparation as a source defect", context do
    for action <- ~w(npm_lockfile nuget_lockfile) do
      project = profile(context, [step(context, "prepare", action), step(context, "check", "check")])

      assert {:ok, %{"status" => "failed", "code" => "lockfile_inconsistent", "step" => ^action} = receipt} =
               ProjectVerification.run(project, @issue, context.binding, action, @attempt)

      assert receipt["next_action"] =~ "check in the dependency lockfile"
      refute ProjectVerification.retryable?(receipt)
      refute Jason.encode!(receipt) =~ "private.example"
    end

    assert trace(context) == "npm_lockfile\nnuget_lockfile\n"
  end

  test "build and formatting reasons include only known diagnostic codes", context do
    project = profile(context, [step(context, "check", "compiler")])

    assert {:ok, %{"status" => "failed", "code" => "source_diagnostics"} = receipt} = verify(project, context)
    assert receipt["reason"] == "Verification reported build or formatting errors IDE0028, CS1234, TS2322."
    assert receipt["next_action"] =~ "saved workspace"
    refute Jason.encode!(receipt) =~ "Private.cs"
    refute Jason.encode!(receipt) =~ "private.example"
  end

  test "a missing executable blocks and private profile tools can supply it", context do
    step = %{"kind" => "check", "label" => "Host tool", "argv" => ["qa-fixture-program-unique"]}
    project = profile(context, [step])
    assert {:ok, %{"status" => "blocked", "code" => "executable_unavailable", "step" => "Host tool"}} = verify(project, context)
    tools = Path.join(context.state, ".symphony/host-tools")
    bin = Path.join(tools, "bin")

    Enum.each([tools, bin], fn path ->
      File.mkdir_p!(path)
      File.chmod!(path, 0o700)
    end)

    binary = Path.join(bin, "qa-fixture-program-unique")
    File.write!(binary, "#!/bin/sh\nexit 0\n")
    File.chmod!(binary, 0o700)
    assert {:ok, %{"status" => "passed"}} = verify(project, context, retry_id: "tool-installed")
  end

  test "worker cancellation stops the process group and leaves an uncertain receipt that is never retried", context do
    project = profile(context, [step(context, "check", "hang")])
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> verify(project, context) end)
    wait_for_file(fixture_file(context, "child-started"))
    assert {:error, :verification_busy} = OperatorVerification.run(@issue)
    assert nil == Task.shutdown(task, :brutal_kill)
    assert {:ok, %{"status" => "interrupted", "code" => "execution_unconfirmed"} = receipt} = verify(project, context)
    refute ProjectVerification.retryable?(receipt)
    assert {:error, :verification_retry_not_allowed} = verify(project, context, retry_id: "confirmation")
    Process.sleep(1_100)
    refute File.exists?(fixture_file(context, "escaped-child"))
    assert trace(context) == "hang\n"
  end

  test "the timeout is shared by all steps and cleans up descendants", context do
    project = profile(context, [step(context, "check", "hang")])
    assert {:ok, %{"status" => "interrupted", "code" => "timed_out", "step" => "hang"}} = verify(project, context, timeout_ms: 450)
    assert File.exists?(fixture_file(context, "child-started"))
    Process.sleep(900)
    refute File.exists?(fixture_file(context, "escaped-child"))
  end

  test "a manual check blocks automatic execution before its command and enables confirmed retry", context do
    project = profile(context, [step(context, "check", "check")])
    owner = self()

    runner = fn "python3", _args, [cd: _workspace] ->
      send(owner, {:manual_started, self()})

      receive do
        :finish_manual -> {"retained manual proof", 0}
      end
    end

    manual = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> OperatorVerification.run(@issue, runner: runner) end)
    assert_receive {:manual_started, pid}, 3_000
    assert {:ok, %{"status" => "blocked", "code" => "verification_busy"} = blocked} = verify(project, context)
    assert ProjectVerification.retryable?(blocked)
    refute File.exists?(fixture_file(context, "calls"))
    send(pid, :finish_manual)
    assert {:ok, %{"status" => "passed", "output" => "retained manual proof"}} = Task.await(manual)
    assert {:ok, %{"status" => "passed"}} = verify(project, context, retry_id: "manual-finished")
    assert OperatorVerification.bound_receipt(@issue)["output"] == "retained manual proof"
  end

  test "an existing OS verification lock prevents overlapping work across BEAM process owners", context do
    project = profile(context, [step(context, "check", "check")])
    cmd = step(context, "check", "hang")["argv"]
    assert {:ok, %{"status" => "passed"} = manual} = OperatorVerification.run(@issue)

    external =
      Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn ->
        VerificationCommand.run(project, context.workspace, [cmd], timeout_ms: 2_000)
      end)

    wait_for_file(fixture_file(context, "child-started"))
    assert {:error, :verification_busy} = OperatorVerification.run(@issue)
    assert OperatorVerification.bound_receipt(@issue) == manual
    assert {:ok, %{"status" => "blocked", "code" => "verification_busy"} = blocked} = verify(project, context)
    assert ProjectVerification.retryable?(blocked)
    assert %{"status" => "timed_out"} = Task.await(external, 5_000)
    assert {:ok, %{"status" => "passed"}} = verify(project, context, retry_id: "lock-cleared")
    assert trace(context) == "manual\nhang\ncheck\n"
  end

  test "unbound or corrupted verification cannot substitute proof or start a command", context do
    project = profile(context, [step(context, "check", "check")])
    assert {:error, :verification_unconfigured} = verify(%{}, context)
    bad = put_in(project["automatic_verification"]["steps"], [%{"kind" => "check", "label" => " ", "argv" => ["true"]}])
    refute ProjectVerification.configured?(bad, "qa")
    refute ProjectVerification.configured?(put_in(bad["automatic_verification"]["steps"], [%{step(context, "check", "check") | "label" => 1}]), "qa")
    refute ProjectVerification.configured?(put_in(bad["automatic_verification"]["steps"], ["bad"]), "qa")
    wrong_binding = %{context.binding | "workflow_id" => "different"}
    assert {:error, :verification_binding_invalid} = ProjectVerification.run(project, @issue, wrong_binding, @occurrence, @attempt)
    assert {:error, :verification_binding_invalid} = ProjectVerification.run(project, @issue, nil, @occurrence, @attempt)
    assert {:error, :verification_binding_invalid} = ProjectVerification.run(project, @issue, context.binding, "../wrong", @attempt)
    assert {:error, :verification_binding_invalid} = verify(%{project | "name" => "another"}, context)

    other_stage = profile(context, [step(context, "check", "check")], "unknown")
    assert {:error, :verification_binding_invalid} = verify(other_stage, context)
    profile(context, [step(context, "check", "check")])

    :sys.replace_state(WorkflowStore, fn state ->
      put_in(state.workflow.config, Map.delete(state.workflow.config, "workflow_reporting"))
    end)

    assert {:error, :verification_binding_invalid} = verify(project, context)
    profile(context, [step(context, "check", "check")])

    filename = OperatorScope.digest({@attempt, @occurrence}) <> ".json"
    path = Path.join([context.state, ".symphony", "automatic-verification", filename])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "{}")
    File.chmod!(path, 0o600)
    assert {:error, :verification_receipt_unavailable} = verify(project, context)
    File.chmod!(path, 0o644)
    assert {:error, :verification_receipt_unavailable} = verify(project, context)
    File.rm!(path)
    File.mkdir!(path)
    assert {:error, :verification_receipt_unavailable} = verify(project, context)
    refute File.exists?(fixture_file(context, "calls"))
  end

  test "a corrupt journal cannot restart a check or accept obsolete proof", context do
    project = profile(context, [step(context, "check", "check")])
    assert {:ok, %{"status" => "passed"} = receipt} = verify(project, context)
    filename = OperatorScope.digest({@attempt, @occurrence}) <> ".json"
    path = Path.join([context.state, ".symphony", "automatic-verification", filename])
    journal = Jason.decode!(File.read!(path))

    for corrupt <- [%{journal | "latest" => nil}, put_in(journal["receipts"]["initial"]["source_sha256"], nil)] do
      File.write!(path, Jason.encode!(corrupt))
      assert {:error, :verification_receipt_unavailable} = verify(project, context)
      refute ProjectVerification.current?(project, @issue, context.binding, receipt)
    end

    assert trace(context) == "check\n"
  end

  test "an unsafe source path prevents verification before any check launches", context do
    project = profile(context, [step(context, "check", "check")])
    File.ln_s!(context.product, Path.join(context.workspace, "unsafe-source"))

    assert {:error, :verification_source_unavailable} = verify(project, context)
    refute File.exists?(fixture_file(context, "calls"))
  end

  test "invalid attempts to invoke the host supervisor cannot yield a passing receipt", context do
    project = profile(context, [step(context, "check", "check")])
    script = Path.join(Path.dirname(context.helper), "symphony_verify.py")
    steps = [step(context, "check", "check")["argv"]]
    assert %{"status" => "supervisor_error"} = VerificationCommand.run(project, context.workspace, steps, timeout_ms: 0)
    File.write!(script, "raise SystemExit(42)\n")
    assert %{"status" => "supervisor_error"} = VerificationCommand.run(project, context.workspace, steps)
    File.write!(script, "print('unexpected reply')\n")
    assert {:ok, %{"status" => "interrupted", "code" => "execution_unconfirmed"}} = verify(project, context)
    assert {:error, :verification_busy_or_board_unavailable} = OperatorVerification.run(@issue)

    File.write!(script, "import sys\nsys.stdin.read()\n")

    silent =
      Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn ->
        VerificationCommand.run(project, context.workspace, steps, timeout_ms: 1)
      end)

    assert {:error, :verification_busy_or_board_unavailable} = OperatorVerification.run(@issue)
    assert %{"status" => "timed_out", "step" => nil} = Task.await(silent, 8_000)
    File.rm!(script)
    assert {:error, :verification_busy_or_board_unavailable} = OperatorVerification.run(@issue)
    assert OperatorVerification.bound_receipt(@issue) == nil
    refute File.exists?(fixture_file(context, "calls"))
  end

  test "an invalid operating-system path produces a safe host supervisor error", context do
    project = profile(context, [step(context, "check", "check")])
    steps = [step(context, "check", "check")["argv"]]
    invalid = context.workspace <> <<0>>
    assert %{"status" => "supervisor_error"} = VerificationCommand.run(project, invalid, steps)
  end

  test "manual verification remains unconfigured when the profile has only automatic checks", context do
    profile(context, [step(context, "check", "check")], "qa", [])
    refute OperatorVerification.available?()
    assert {:error, :host_verification_unconfigured} = OperatorVerification.run(@issue)
    File.rm!(Path.join(context.state, "identity.json"))
    assert OperatorVerification.bound_receipt(@issue) == nil
  end

  defp verify(project, context, opts \\ []), do: ProjectVerification.run(project, @issue, context.binding, @occurrence, @attempt, opts)

  defp step(context, kind, action) do
    %{"kind" => kind, "label" => action, "argv" => ["python3", context.script, action, "fake-private-argv"]}
  end

  defp registration(workspace, artifacts) do
    %{
      "workspace" => workspace,
      "artifact_folder" => artifacts,
      "workflow_id" => "fixture-workflow",
      "identifier" => @issue.identifier,
      "issue_id" => @issue.id,
      "branch" => "codex/fixture"
    }
  end

  defp profile(context, steps, stage \\ "qa", manual \\ :default) do
    project = %{
      "id" => "verification-fixture",
      "name" => "Verification fixture",
      "repository_key" => "fixture",
      "repository" => context.product,
      "origin" => Path.join(context.root, "origin.git"),
      "base_branch" => "main",
      "linear_project" => "fixture-board",
      "state_root" => context.state,
      "helper" => context.helper,
      "verification" => if(manual == :default, do: ["python3", context.script, "manual"], else: manual),
      "automatic_verification" => %{"stage" => stage, "steps" => steps}
    }

    identity = Map.take(project, ~w(id linear_project repository repository_key origin)) |> Map.put("tracker_endpoint", @endpoint)
    identity_path = Path.join(context.state, "identity.json")
    File.write!(identity_path, Jason.encode!(identity))
    File.chmod!(identity_path, 0o600)

    config = %{
      "project" => project,
      "workspace" => %{"root" => context.state},
      "tracker" => %{"kind" => "linear", "provider" => %{"project_slug" => "fixture-board", "api_key" => "fixture", "endpoint" => @endpoint}}
    }

    {:ok, settings} = Config.Schema.parse(config)
    workflow_config = Map.put(config, "workflow_reporting", %{"stages" => [%{"id" => "qa"}]})
    :sys.replace_state(WorkflowStore, &%{&1 | settings: settings, workflow: %{&1.workflow | config: workflow_config}})
    project
  end

  defp fixture_file(context, name), do: Path.join([context.workspace, ".fixture", name])
  defp marker(context, name, text), do: File.write!(fixture_file(context, name), text)
  defp trace(context), do: context |> fixture_file("calls") |> File.read!()

  defp wait_for_file(path, attempts \\ 300)
  defp wait_for_file(path, 0), do: flunk("Timed out waiting for fixture file #{path}")

  defp wait_for_file(path, attempts) do
    if File.exists?(path) do
      :ok
    else
      Process.sleep(10)
      wait_for_file(path, attempts - 1)
    end
  end

  defp git(workspace, args), do: assert({_, 0} = System.cmd("git", args, cd: workspace, stderr_to_stdout: true))

  defp write_fixture_script(scripts, workspace) do
    path = Path.join(scripts, "probe.py")

    File.write!(path, """
    import json
    import os
    from pathlib import Path
    import subprocess
    import sys
    from time import sleep

    action = sys.argv[1]
    marker = Path(#{Jason.encode!(Path.join(workspace, ".fixture"))})
    with (marker / "calls").open("a") as calls:
        calls.write(action + "\\n")
    env = {
        "credentials": [key for key in #{Jason.encode!(@secret_keys)} if key in os.environ],
        "home": os.environ["HOME"],
        "cwd": str(Path.cwd()),
    }
    (marker / "environment.json").write_text(json.dumps(env))
    diagnostics = {
        "registry": "npm error code EAI_AGAIN",
        "sdk": "A compatible .NET SDK was not found. Requested SDK version: 10.0.402",
        "browser_missing": "browserType.launch: Executable doesn't exist at /private/chromium",
        "browser_launch": "MachPortRendezvousServer failed to register",
        "loopback": "Error: connect ECONNREFUSED 127.0.0.1:5120",
        "assertion": "Failed: 1, Passed: 125, Skipped: 0, Test Run Failed",
        "npm_lockfile": "npm error npm ci can only install packages when your package.json and package-lock.json are in sync.",
        "nuget_lockfile": "error NU1004: The package reference has changed for this framework.",
        "compiler": "/private/Private.cs(8,20): error IDE0028: Private diagnostic.\\n"
                    "Private.cs(8,20): error IDE0028: Private diagnostic.\\n"
                    "Private.cs(8,20): error CS1234: Private diagnostic.\\n"
                    "Private.ts(8,20): error TS2322: Private diagnostic.\\n"
                    "Other: error XX5555: Not a compiler error.",
    }
    if action in diagnostics:
        print(diagnostics[action] + " https://private.example/?token=fixture-secret", file=sys.stderr)
        sys.exit(1)
    if action == "manual":
        print("manual output")
    elif action == "prepare" and not (marker / "allow-prep").exists():
        print("fixture-secret invisible stdout", file=sys.stderr)
        sys.exit(5)
    elif action == "fail":
        print("fixture-secret invisible stdout", file=sys.stderr)
        sys.exit(7)
    elif action == "modify":
        Path("source.txt").write_text("changed during host verification")
    elif action == "editorconfig":
        settings = {
            "ancestor_boundary": (Path.cwd().parent / ".editorconfig").read_text(),
            "repository_config": Path("service/.editorconfig").read_text(),
            "new_root_config": Path(".editorconfig").exists(),
        }
        (marker / "resolved-editorconfig").write_text(json.dumps(settings))
    elif action == "read_snapshot":
        (marker / "snapshot-ready").touch()
        while not (marker / "read-snapshot").exists():
            sleep(0.01)
        (marker / "checked-source").write_text(Path("source.txt").read_text())
        while not (marker / "complete-snapshot-check").exists():
            sleep(0.01)
    elif action == "hang":
        subprocess.Popen(
            [sys.executable, "-c", "from pathlib import Path; from time import sleep; import sys; sleep(1); Path(sys.argv[1]).touch()",
             str(marker / "escaped-child")]
        )
        (marker / "child-started").touch()
        sleep(10)
    """)

    path
  end
end
