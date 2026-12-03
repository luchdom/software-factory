defmodule SymphonyElixir.ProjectOperatorTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{OperatorBoard, OperatorScope, OperatorState, OperatorVerification, PathSafety, WorkflowStore}

  @issue %{id: "d2e276c9-ad4a-4a88-a40c-7f9899404a55", identifier: "CAT-12"}

  setup do
    {:ok, tmp} = PathSafety.canonicalize(System.tmp_dir!())
    root = Path.join(tmp, "symphony-project-operator-#{System.unique_integer([:positive])}")
    repo = Path.join(root, "catalogue")
    state_root = Path.join(root, "state")
    worktree = Path.join(repo, ".ai/worktrees/catalogue-cat-12")
    folder = Path.join(repo, ".ai/work/2026-11-18--CAT-12--sample")
    helper = Path.join(root, "operator_fixture.py")
    File.mkdir_p!(folder)
    File.write!(Path.join(repo, "README.md"), "# Catalogue\n")
    git(repo, ["init", "-q"])
    git(repo, ["add", "README.md"])
    git(repo, ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "Initial catalogue"])
    git(repo, ["worktree", "add", "-qb", "fixture-cat-12", worktree, "HEAD"])

    # This fixture substitutes the registered binding at the host-helper boundary.
    binding = %{
      identifier: @issue.identifier,
      issue_id: @issue.id,
      workspace: worktree,
      artifact_folder: folder,
      workflow_id: "fake-registration"
    }

    File.write!(helper, "import sys\nassert sys.argv[1] == 'inspect'\nprint(#{Jason.encode!(Jason.encode!(binding))})\n")

    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory", workspace_root: state_root)
    original = :sys.get_state(WorkflowStore)

    on_exit(fn ->
      :sys.replace_state(WorkflowStore, fn _ -> original end)
      File.rm_rf!(root)
    end)

    profile = %{
      "name" => "Catalogue",
      "linear_project" => "catalogue-board",
      "repository" => repo,
      "state_root" => state_root,
      "helper" => helper,
      "verification" => ["git", "status", "--short"]
    }

    set_profile(profile)
    %{worktree: worktree, folder: folder, repo: repo, profile: profile}
  end

  test "the board reads artifacts for the bound Linear UUID without trusting the workpad", context do
    other_folder = Path.join(context.repo, ".ai/work/other-issue")
    File.mkdir_p!(other_folder)
    File.write!(Path.join(other_folder, "private.md"), "other issue")
    File.write!(Path.join(context.folder, "plan.md"), "approved plan")
    File.ln_s!(Path.join(other_folder, "private.md"), Path.join(context.folder, "link.md"))
    File.ln!(Path.join(other_folder, "private.md"), Path.join(context.folder, "hardlink.md"))
    File.write!(Path.join(context.worktree, "product.txt"), "implementation")
    workpad = "## Symphony Workpad\nRegistered artifact folder: #{other_folder}"

    item = OperatorBoard.work_item(raw_issue(workpad))
    assert item.workspace == context.worktree
    assert File.regular?(Path.join(item.workspace, ".git"))
    assert item.artifacts == ["plan.md"]
    assert {:ok, "approved plan"} = OperatorBoard.artifact(item, workpad, "plan.md")
    assert OperatorBoard.changes(item) =~ "product.txt"
    refute File.exists?(Path.join(context.repo, "product.txt"))
    assert {:error, :artifact_unavailable} = OperatorBoard.artifact(item, workpad, "hardlink.md")

    wrong_issue = OperatorBoard.work_item(Map.put(raw_issue(workpad), "id", "another-provider-uuid"))
    assert wrong_issue.workspace == nil
    assert wrong_issue.artifacts == []
    assert {:error, :artifact_unavailable} = OperatorBoard.artifact(wrong_issue, workpad, "plan.md")
  end

  test "profile command runs in the registered worktree and a changed or removed command invalidates its pass", context do
    File.write!(Path.join(context.worktree, "selected.txt"), "local")
    assert OperatorVerification.available?()
    assert {:ok, receipt} = OperatorVerification.run(@issue)
    assert receipt["argv"] == ["git", "status", "--short"]
    assert receipt["status"] == "passed"
    assert receipt["output"] =~ "selected.txt"
    assert receipt["issue_id"] == @issue.id
    assert OperatorVerification.receipt(@issue) == receipt

    set_profile(%{context.profile | "verification" => ["git", "diff"]})
    assert OperatorVerification.receipt(@issue)["status"] == "stale"
    set_profile(%{context.profile | "verification" => []})
    refute OperatorVerification.available?()
    assert {:error, :host_verification_unconfigured} = OperatorVerification.run(@issue)
    assert OperatorVerification.receipt(@issue)["output"] == receipt["output"]
    assert OperatorVerification.receipt(%{@issue | id: "wrong"}) == nil
  end

  test "host verification removes the profile's tracker credential from a product process", %{profile: profile} do
    variable = "CATALOGUE_BOARD_CREDENTIAL"
    previous = System.get_env(variable)
    on_exit(fn -> SymphonyElixir.TestSupport.restore_env(variable, previous) end)
    System.put_env(variable, "fixture-value")

    check = ["python3", "-c", "import os,sys; sys.exit(int('CATALOGUE_BOARD_CREDENTIAL' in os.environ or 'PATH' not in os.environ))"]
    set_profile(%{profile | "verification" => check})

    :sys.replace_state(WorkflowStore, fn state ->
      settings = state.settings
      %{state | settings: %{settings | tracker: %{settings.tracker | secret_environment_names: [variable]}}}
    end)

    assert {:ok, %{"status" => "passed"}} = OperatorVerification.run(@issue)
  end

  test "requeue checks the current project, board revision and local hold, preserving Linear and intake", %{profile: profile} do
    {profile, scope} = bind_verified_profile(profile)
    issue = raw_issue("")
    item = OperatorBoard.work_item(issue)
    held_at = "2026-11-18T12:00:00Z"
    hold = %{"identifier" => item.identifier, "held_at" => held_at, "reason" => "awaiting_review"}
    review_mode(profile)
    set_hold(item, hold)

    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end})
    wait_for_board()

    query = fn issue ->
      fn "query SymphonyReviewedIssue" <> _, %{"id" => id} ->
        assert id == item.id
        {:ok, %{"data" => %{"issue" => issue}}}
      end
    end

    assert {:error, _} = OperatorBoard.requeue_review(item, "stale hold", "", query.(issue))
    exact = Map.put(item, :expected_scope, scope)
    deny_query = fn _, _ -> flunk("review read crossed scope") end

    assert {:error, :scope_unavailable} =
             OperatorBoard.requeue_review(%{exact | expected_scope: "other-scope"}, held_at, "", deny_query)

    set_profile(nil)
    assert {:error, :review_hold_changed} = OperatorBoard.requeue_review(exact, held_at, "", deny_query)
    assert Orchestrator.snapshot().operator.holds[item.id] == hold
    set_profile(profile)

    assert {:error, _} = OperatorBoard.requeue_review(item, held_at, "", query.(put_in(issue, ["project", "slugId"], "other-board")))
    assert {:error, _} = OperatorBoard.requeue_review(item, held_at, "", query.(Map.put(issue, "updatedAt", "newer")))
    changed_workpad = raw_issue("## Symphony Workpad\n### Durable capability blocker\nMachPortRendezvousServer")
    assert {:error, _} = OperatorBoard.requeue_review(item, held_at, "", query.(changed_workpad))
    assert {:error, _} = OperatorBoard.requeue_review(item, held_at, "", query.(put_in(issue, ["comments", "pageInfo", "hasNextPage"], true)))
    assert {:error, _} = OperatorBoard.requeue_review(item, held_at, "", query.(Map.delete(issue, "comments")))
    replacement = %{hold | "held_at" => "later-hold"}

    replace_hold = fn text, vars ->
      set_hold(item, replacement)
      query.(issue).(text, vars)
    end

    assert {:error, :stale_review} = OperatorBoard.requeue_review(item, held_at, "", replace_hold)
    assert Orchestrator.snapshot().operator.holds[item.id] == replacement
    set_hold(item, hold)

    assert {:ok, saved} = OperatorBoard.requeue_review(exact, held_at, "Check the contrast", query.(issue))
    assert saved.paused
    refute Map.has_key?(saved.holds, item.id)
    assert saved.instructions[item.id] == "Check the contrast"
    assert {:error, _} = OperatorBoard.requeue_review(item, held_at, "Again", query.(issue))

    stopped_at = "2026-11-18T12:30:00.123456Z"
    stopped = %{"identifier" => item.identifier, "stopped_at" => stopped_at, "reason" => "Stopped by operator"}
    :sys.replace_state(Orchestrator, &%{&1 | operator: %{&1.operator | holds: %{item.id => stopped}}})
    assert {:error, _} = OperatorBoard.requeue_review(item, held_at, "", query.(issue))
    assert {:ok, %{paused: true, holds: holds}} = OperatorBoard.requeue_review(item, stopped_at, "", query.(issue))
    assert holds == %{}
  end

  test "a recovered or early stopped Todo without a workspace can only retry a safe host registration", %{profile: profile} do
    helper = profile["helper"]
    File.write!(helper, "import sys\nsys.exit(3 if sys.argv[1] == 'inspect-recovery' else 1)\n")
    issue = raw_issue("")
    item = OperatorBoard.work_item(issue)
    assert item.workspace == nil
    review_mode(profile)
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end})
    wait_for_board()

    read = fn "query SymphonyReviewedIssue" <> _, %{"id" => _id} -> {:ok, %{"data" => %{"issue" => issue}}} end
    token = "2026-11-18T12:45:00.123456Z"
    completed = %{"identifier" => item.identifier, "reason" => "awaiting_review", "held_at" => token}
    recovered = Map.put(completed, "recovered", true)
    stopped = %{"identifier" => item.identifier, "reason" => "Stopped by operator", "stopped_at" => token}
    set_hold(item, completed)
    assert {:error, _} = OperatorBoard.requeue_review(item, token, "", read)

    for hold <- [recovered, stopped] do
      set_hold(item, hold)
      assert {:error, _} = OperatorBoard.requeue_review(item, "earlier-token", "", read)
      assert {:ok, %{paused: true, holds: holds}} = OperatorBoard.requeue_review(item, token, "", read)
      assert holds == %{}
    end

    set_hold(item, recovered)
    refute OperatorBoard.review_workspace?(%{item | state: "In Progress"}, recovered)
    File.write!(helper, "import sys\nsys.exit(1)\n")
    assert {:error, _} = OperatorBoard.requeue_review(item, token, "", read)
    assert Orchestrator.snapshot().operator.holds[item.id] == recovered
  end

  test "profile board disables an unconfigured verifier and ignores a missing provider UUID", %{profile: profile} do
    set_profile(%{profile | "verification" => []})
    raw = raw_issue("")
    item = OperatorBoard.work_item(raw)
    assert OperatorBoard.work_item(Map.put(raw, "id", nil)).workspace == nil
    start_supervised!({OperatorBoard, fetch: fn -> {:ok, [item]} end})
    wait_for_board()
    assert {:error, :host_verification_unconfigured} = OperatorBoard.verify(item.id)
    assert {:error, :review_hold_changed} = OperatorBoard.requeue_review(%{item | revision: "old"}, "hold", "")
  end

  defp review_mode(profile) do
    original = :sys.get_state(Orchestrator)
    on_exit(fn -> :sys.replace_state(Orchestrator, fn _ -> original end) end)
    path = Path.join(profile["state_root"], "operator-state.json")
    :sys.replace_state(Orchestrator, &%{&1 | hold_for_review: true, operator_state_path: path})
  end

  defp set_hold(item, hold) do
    :sys.replace_state(Orchestrator, &%{&1 | operator: %{&1.operator | paused: true, holds: %{item.id => hold}}})
  end

  defp set_profile(profile) do
    :sys.replace_state(WorkflowStore, fn state -> %{state | settings: %{state.settings | project: profile}} end)
  end

  defp bind_verified_profile(profile) do
    endpoint = "http://127.0.0.1:9/graphql"
    profile = Map.put(profile, "id", "catalogue-fixture")
    identity = profile |> Map.take(~w(id repository linear_project)) |> Map.put("tracker_endpoint", endpoint)
    :ok = OperatorState.save(Path.join(profile["state_root"], "identity.json"), identity)

    :sys.replace_state(WorkflowStore, fn %{settings: settings} = state ->
      tracker = %{settings.tracker | kind: "linear", project_slug: profile["linear_project"], endpoint: endpoint}
      %{state | settings: %{settings | tracker: tracker, project: profile}}
    end)

    {:ok, %{id: scope}} = OperatorScope.current()
    {profile, scope}
  end

  defp raw_issue(body) do
    %{
      "id" => @issue.id,
      "identifier" => @issue.identifier,
      "title" => "Catalogue search",
      "updatedAt" => "v1",
      "project" => %{"slugId" => "catalogue-board"},
      "state" => %{"name" => "Todo", "type" => "unstarted"},
      "comments" => %{"nodes" => [%{"body" => body, "updatedAt" => "v1"}], "pageInfo" => %{"hasNextPage" => false}}
    }
  end

  defp wait_for_board(remaining \\ 50)
  defp wait_for_board(0), do: flunk("board failed to load")

  defp wait_for_board(remaining) do
    if OperatorBoard.snapshot().updated_at == nil do
      Process.sleep(10)
      wait_for_board(remaining - 1)
    end
  end

  defp git(repo, args) do
    {_output, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
  end
end
