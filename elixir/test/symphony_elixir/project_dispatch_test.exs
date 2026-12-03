defmodule SymphonyElixir.ProjectDispatchTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.Codex.AppServer
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.PathSafety
  alias SymphonyElixir.Project
  alias SymphonyElixir.Tracker
  alias SymphonyElixir.Tracker.Issue
  alias SymphonyElixir.Workflow
  alias SymphonyElixir.WorkflowStore
  alias SymphonyElixir.Workspace

  @startup_workflow Path.expand("../fixtures/startup_workflow.md", __DIR__)
  @snapshot_env ~w(SYMPHONY_PROJECT_SNAPSHOT SYMPHONY_PROJECT_SNAPSHOT_SHA256)
  @issue %Issue{id: "fa17eb44-d1d2-46d2-b814-62c035461ff1", identifier: "EX-1", state: "Todo", title: "Fixture"}

  @tag :tmp_dir
  test "profile startup binds one immutable workflow and protects the registered issue directories", %{tmp_dir: tmp} do
    {:ok, root} = PathSafety.canonicalize(tmp)
    config = config(root)
    repo = config["project"]["repository"]
    worktree = Path.join(repo, ".ai/worktrees/example")
    artifacts = Path.join(repo, ".ai/work/example")
    Enum.each([worktree, artifacts], &File.mkdir_p!/1)
    File.write!(Path.join(worktree, "implementation.txt"), "local work")
    File.write!(Path.join(artifacts, "plan.md"), "sample plan")

    registration = %{
      workspace: worktree,
      artifact_folder: artifacts,
      workflow_id: "demo-workflow",
      identifier: @issue.identifier,
      issue_id: @issue.id,
      branch: "codex/example"
    }

    # Return a fixed registration so a different issue exercises the Elixir identity guard.
    File.write!(config["project"]["helper"], "print(#{inspect(Jason.encode!(registration))})\n")

    with_profile(root, config, fn snapshot ->
      assert Project.current()["id"] == "demo"
      assert {:ok, ^worktree} = Workspace.create_for_issue(@issue)
      assert {:ok, %{"artifact_folder" => ^artifacts}} = Project.inspect_issue(@issue.identifier)
      assert {:error, :invalid_project_issue_registration} = Project.inspect_issue(%{@issue | id: "another-uuid"})
      assert {:error, :remote_project_workspaces_unsupported} = Workspace.create_for_issue(@issue, "remote.example")
      assert {:error, :remote_project_workspaces_unsupported} = AppServer.start_session(worktree, worker_host: "remote.example")
      assert {:error, :project_issue_identity_required} = AppServer.start_session(worktree)
      assert {:error, :project_workspace_mismatch} = AppServer.start_session(artifacts, issue: @issue)
      assert {:error, :unregistered_project_review_workspace} = AppServer.start_session(worktree, read_only: true)

      binding = Tracker.bind_agent_tools()
      assert binding.tool_specs == []
      assert "LINEAR_API_KEY" in binding.secret_environment_names
      assert %{"success" => false} = Tracker.execute_bound_agent_tool(binding, "linear_graphql", %{})

      assert {:ok, []} = Workspace.remove(worktree)
      assert {:ok, []} = Workspace.remove_recorded(worktree, nil)
      assert {:ok, []} = Workspace.remove_recorded(artifacts, "remote.example")
      assert :ok = Workspace.remove_issue_workspaces(@issue)
      assert File.read!(Path.join(worktree, "implementation.txt")) == "local work"
      assert File.read!(Path.join(artifacts, "plan.md")) == "sample plan"

      File.write!(snapshot, "---\ntracker:\n  kind: memory\n---\nchanged")
      assert :ok = WorkflowStore.force_reload()
      assert {:ok, %{prompt: "Approved policy"}} = Workflow.current()
      assert Project.current()["linear_project"] == "board-1"
      assert {:error, :project_snapshot_requires_launcher} = Workflow.load(snapshot)

      # A second store must also reject the replacement during initialization.
      assert {:error, :project_snapshot_requires_launcher} = GenServer.start(WorkflowStore, [])
    end)

    assert Project.current() == nil
    assert {:ok, admitted} = Schema.parse(config)
    opts = [settings: admitted, workspace_root: config["project"]["state_root"]]
    assert {:ok, ^worktree} = Workspace.create_for_issue(@issue, nil, opts)
    assert {:ok, []} = Workspace.remove_recorded(worktree, nil, opts)
    assert File.read!(Path.join(worktree, "implementation.txt")) == "local work"
    assert File.read!(Path.join(artifacts, "plan.md")) == "sample plan"
  end

  @tag :tmp_dir
  test "a legacy process keeps its board when a project profile requires a restart", %{tmp_dir: tmp} do
    Workflow.set_workflow_file_path(@startup_workflow)
    {:ok, legacy_store} = GenServer.start(WorkflowStore, [])
    on_exit(fn -> GenServer.stop(legacy_store) end)

    with_profile(tmp, config(tmp), fn _path ->
      assert {:error, :project_profile_requires_restart} = GenServer.call(legacy_store, :force_reload)
      assert {:ok, %{project: nil, tracker: %{kind: "memory"}}} = GenServer.call(legacy_store, :settings)
      assert Project.current()["linear_project"] == "board-1"
    end)
  end

  @tag :tmp_dir
  test "registration rejects incomplete helper responses and directories outside the product", %{tmp_dir: tmp} do
    {:ok, root} = PathSafety.canonicalize(tmp)
    config = config(root)
    project = config["project"]
    worktree = Path.join(project["repository"], ".ai/worktrees/example")
    artifacts = Path.join(project["repository"], ".ai/work/example")
    Enum.each([worktree, artifacts], &File.mkdir_p!/1)

    registration = %{
      identifier: @issue.identifier,
      issue_id: @issue.id,
      workflow_id: "demo-workflow",
      workspace: worktree,
      artifact_folder: artifacts
    }

    with_profile(root, config, fn _path ->
      assert {:error, :invalid_project_issue_registration} = Project.inspect_issue(nil)

      for response <- [
            [],
            %{registration | identifier: "OTHER-7"},
            Map.delete(registration, :workspace),
            %{registration | artifact_folder: root}
          ] do
        File.write!(project["helper"], "print(#{inspect(Jason.encode!(response))})\n")
        assert {:error, :invalid_project_issue_registration} = Project.inspect_issue(@issue)
      end
    end)
  end

  @tag :tmp_dir
  test "an unavailable Python interpreter leaves the issue unprepared", %{tmp_dir: tmp} do
    with_profile(tmp, config(tmp), fn _path ->
      previous_path = System.fetch_env!("PATH")
      System.put_env("PATH", tmp)

      try do
        assert {:error, {:project_workspace_helper_unavailable, :enoent}} = Project.prepare(@issue)
      after
        System.put_env("PATH", previous_path)
      end
    end)
  end

  @tag :tmp_dir
  test "schema rejects project settings for another board, workspace, remote worker or hook", %{tmp_dir: tmp} do
    config = config(tmp)

    for invalid <- [
          update_in(config, ["project"], &Map.delete(&1, "id")),
          put_in(config, ["project", "helper"], "relative/helper.py"),
          put_in(config, ["tracker", "provider", "project_slug"], "other-board"),
          put_in(config, ["workspace", "root"], Path.join(tmp, "elsewhere")),
          Map.put(config, "worker", %{"ssh_hosts" => ["remote.example"]}),
          Map.put(config, "hooks", %{"after_create" => "false"}),
          Map.put(config, "codex", %{"allow_workspace_git_write" => true})
        ] do
      assert {:error, {:invalid_workflow_config, _reason}} = Schema.parse(invalid)
    end
  end

  defp config(root) do
    state_root = Path.join(root, "state")

    project = %{
      "id" => "demo",
      "name" => "Example project",
      "repository_key" => "demo-app",
      "repository" => Path.join(root, "product"),
      "origin" => Path.join(root, "origin.git"),
      "base_branch" => "main",
      "linear_project" => "board-1",
      "state_root" => state_root,
      "helper" => Path.join(root, "fixture.py"),
      "guidance" => ["AGENTS.md"]
    }

    %{
      "project" => project,
      "tracker" => %{
        "kind" => "linear",
        "provider" => %{"project_slug" => "board-1", "api_key" => "fixture", "endpoint" => "http://127.0.0.1:1"}
      },
      "workspace" => %{"root" => state_root},
      "polling" => %{"interval_ms" => 60_000}
    }
  end

  defp with_profile(root, config, test) do
    path = Path.join(root, "snapshot.md")
    contents = "---\n#{Jason.encode!(config)}\n---\nApproved policy\n"
    File.write!(path, contents)
    previous_env = Map.new(@snapshot_env, &{&1, System.get_env(&1)})
    :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, WorkflowStore)

    try do
      System.put_env("SYMPHONY_PROJECT_SNAPSHOT", path)
      System.put_env("SYMPHONY_PROJECT_SNAPSHOT_SHA256", :crypto.hash(:sha256, contents) |> Base.encode16(case: :lower))
      Application.put_env(:symphony_elixir, :workflow_file_path, path)

      assert {:ok, %{settings: %{project: %{"id" => "demo"}}, workspace_root: workspace_root}} =
               WorkflowStore.workspace_settings()

      assert workspace_root == config["workspace"]["root"]
      {:ok, _store} = Supervisor.restart_child(SymphonyElixir.Supervisor, WorkflowStore)
      test.(path)
    after
      Supervisor.terminate_child(SymphonyElixir.Supervisor, WorkflowStore)

      Enum.each(previous_env, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)

      # A preceding test may have removed its temporary workflow. Start the store
      # with the same in-memory tracker used when the test application boots.
      Workflow.set_workflow_file_path(@startup_workflow)
      {:ok, _store} = Supervisor.restart_child(SymphonyElixir.Supervisor, WorkflowStore)
      assert {:ok, %{tracker: %{kind: "memory"}}} = WorkflowStore.settings()
    end
  end
end
