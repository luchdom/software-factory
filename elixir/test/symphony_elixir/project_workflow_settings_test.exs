defmodule SymphonyElixir.ProjectWorkflowSettingsTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.PathSafety
  alias SymphonyElixir.ProjectWorkflowSettings, as: Settings

  setup %{tmp_dir: dir} do
    {:ok, repo} = PathSafety.canonicalize(dir)
    path = Path.join(repo, ".ai/workflow.json")
    :ok = File.mkdir_p(Path.dirname(path))
    project = %{"repository" => repo, "repository_key" => "example", "intake_settings" => ".ai/workflow.json"}
    data = %{"schemaVersion" => 1, "repositoryKey" => "example", "linear" => %{"projectSlug" => "example-board"}, "symphony" => %{"promoteBacklog" => false}}
    %{repo: repo, path: path, project: project, data: data}
  end

  @moduletag :tmp_dir
  test "only the dedicated workflow file admits new work", %{project: project, data: data, path: path} do
    assert is_nil(Settings.status(nil))
    assert Settings.admissible?(nil)
    refute Settings.admissible?(%{"intake_settings" => ".ai/loop.json"})
    File.write!(Path.join(Path.dirname(path), "loop.json"), Jason.encode!(data))
    assert %{status: :missing, editable: true, revision: "missing"} = Settings.status(project)
    refute Settings.admissible?(project)
    bytes = Jason.encode!(data)
    File.write!(path, bytes)
    expected = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    assert %{status: :ready, revision: ^expected, board: "example-board", promote_backlog: false, message: nil} = Settings.status(project)
    assert Settings.admissible?(project)
    assert %{status: :invalid} = Settings.status(Map.put(project, "linear_project", "different"))

    for contents <- [
          "{}",
          "{",
          String.replace(bytes, ~s("schemaVersion"), ~s("schemaVersion":1,"schemaVersion")),
          Jason.encode!(put_in(data["linear"]["projectSlug"], "00000000-0000-0000-0000-000000000000"))
        ] do
      File.write!(path, contents)
      assert %{status: :invalid, editable: true} = Settings.status(project)
    end

    File.write!(path, String.duplicate("a", 65_537))
    assert %{status: :invalid, editable: false} = Settings.status(project)
    File.rm!(path)
    File.ln_s!(Path.join(Path.dirname(path), "loop.json"), path)
    assert %{status: :invalid, editable: false} = Settings.status(project)
  end

  test "setup reports the host activation result and enforces its registered port", %{repo: repo, project: project, data: data, path: path} do
    File.write!(path, Jason.encode!(data))

    project =
      Map.merge(project, %{
        "setup_required" => true,
        "state_root" => repo,
        "port" => 4444,
        "id" => "example",
        "name" => "Example",
        "origin" => "test",
        "base_branch" => "main",
        "helper" => Path.join(repo, "symphony_workspace.py")
      })

    assert %{message: "Starting" <> _} = Settings.status(project)
    message = Path.join(repo, "setup-test")
    File.write!(message, "Set LINEAR_API_KEY to start the project.")
    assert %{message: "Set LINEAR_API_KEY to start the project."} = Settings.status(Map.put(project, "setup_status_file", message))
    assert %{message: "Starting" <> _} = Settings.status(Map.put(project, "setup_status_file", path))

    settings = %{
      project: project,
      tracker: %{kind: "memory"},
      server: %{host: "127.0.0.1", port: 4444},
      workspace: %{root: repo},
      worker: %{ssh_hosts: []},
      codex: %{allow_workspace_git_write: false},
      hooks: %{after_create: nil, before_run: nil, after_run: nil, before_remove: nil}
    }

    assert :ok = SymphonyElixir.Project.validate_settings(settings)
    assert {:error, _} = SymphonyElixir.Project.validate_settings(put_in(settings.server.port, 5555))
  end

  test "host writer reports invalid input and OS errors", %{project: project, repo: repo} do
    assert {:error, _} = Settings.save(nil, "missing", nil, false)
    project = Map.put(project, "helper", Path.join(repo, "symphony_workspace.py"))
    assert {:error, _} = Settings.save(project, "missing", "example-board", false)
    original = System.fetch_env!("PATH")

    try do
      System.put_env("PATH", repo)
      assert {:error, message} = Settings.save(project, "missing", "example-board", false)
      assert message =~ "could not start"
    after
      System.put_env("PATH", original)
    end
  end
end
