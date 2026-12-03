defmodule SymphonyElixir.ManagedProjectTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.ManagedProject

  setup do
    root = Path.dirname(Workflow.workflow_file_path())
    path = Path.join(root, "authority.json")
    variables = ManagedProject.environment() ++ ~w(SYMPHONY_PROJECT_ID SYMPHONY_INTAKE_OWNER)
    previous = Enum.map(variables, &{&1, System.get_env(&1)})
    on_exit(fn -> Enum.each(previous, fn {name, value} -> restore_env(name, value) end) end)
    Enum.each(variables, &System.delete_env/1)
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory", workspace_root: root)
    %{path: path, root: root}
  end

  test "only the exact active project, owner, lease and private grant permit intake", %{path: path} do
    assert ManagedProject.authorize() == :ok
    refute ManagedProject.managed?()
    assert ManagedProject.settings_origin() == nil

    System.put_env("SYMPHONY_MANAGER_AUTHORITY", path)
    assert ManagedProject.managed?()
    assert ManagedProject.authorize() == {:error, :managed_project_inactive}
    configure(path)
    assert ManagedProject.settings_origin() == "http://127.0.0.1:4911"
    System.put_env("SYMPHONY_MANAGER_URL", "http://127.0.0.1:4911/unexpected")
    assert ManagedProject.settings_origin() == nil

    write_grant(path)
    assert ManagedProject.authorize() == :ok
    File.chmod!(path, 0o644)
    refute ManagedProject.admitted?()
    write_grant(path, %{"phase" => "switching"})
    refute ManagedProject.admitted?()
    write_grant(path, %{"owner" => "external"})
    refute ManagedProject.admitted?()
    System.put_env("SYMPHONY_INTAKE_OWNER", "external")
    assert ManagedProject.admitted?()
    write_grant(path, %{"owner" => "external", "lease" => "expired"})
    refute ManagedProject.admitted?()
    File.write!(path, "invalid")
    refute ManagedProject.admitted?()
  end

  test "pause can drain the old scheduler but stale resume cannot reopen it", %{path: path, root: root} do
    configure(path)
    write_grant(path)
    name = __MODULE__.Scheduler
    start_supervised!({Orchestrator, name: name, operator_state_path: Path.join(root, "operator.json")})
    assert {:ok, %{paused: false}} = Orchestrator.operator_control(name, :continue_intake)
    refute Orchestrator.snapshot(name, 1_000).ready_to_release
    write_grant(path, %{"phase" => "switching"})
    assert {:ok, %{paused: true}} = Orchestrator.operator_control(name, :pause)
    assert {:error, :managed_project_inactive} = Orchestrator.operator_control(name, :continue_intake)
    assert {:error, :managed_project_inactive} = Orchestrator.operator_control(name, :release, %{"id" => "fixture"})
    assert {:error, :managed_project_inactive} = Orchestrator.decision_reservation(name, :acquire, "fixture")
    assert Orchestrator.snapshot(name, 1_000).ready_to_release

    for {hold, release} <- [
          {%{"reason" => "awaiting_review", "review_state" => "In Review"}, true},
          {%{"reason" => "delivered"}, true},
          {%{"reason" => "native_delivery"}, false}
        ] do
      :sys.replace_state(name, &put_in(&1.operator.holds, %{"fixture" => hold}))
      assert Orchestrator.snapshot(name, 1_000).ready_to_release == release
    end

    :sys.replace_state(name, &%{&1 | delivery_task: %{id: "fixture"}})

    assert %{ready_to_release: false, release_activity: %{issue_id: "fixture", phase: "Finishing publication"}} =
             Orchestrator.snapshot(name, 1_000)
  end

  test "draining retries require the outgoing Symphony activation", %{path: path} do
    assert ManagedProject.retry_authority() == :normal
    configure(path)
    write_grant(path)
    assert ManagedProject.retry_authority() == :normal

    write_grant(path, %{"phase" => "switching"})
    assert ManagedProject.retry_authority() == :draining
    assert ManagedProject.authorize() == {:error, :managed_project_inactive}

    for changes <- [
          %{"lease" => "different-activation"},
          %{"project" => "different-project"},
          %{"phase" => "starting"},
          %{"owner" => "external"}
        ] do
      write_grant(path, Map.put_new(changes, "phase", "switching"))
      assert ManagedProject.retry_authority() == :unavailable
    end

    System.put_env("SYMPHONY_INTAKE_OWNER", "external")
    assert ManagedProject.retry_authority() == :unavailable
    System.delete_env("SYMPHONY_INTAKE_OWNER")

    write_grant(path, %{"phase" => "switching"})
    File.chmod!(path, 0o644)
    assert ManagedProject.retry_authority() == :unavailable
  end

  defp configure(path) do
    System.put_env(%{
      "SYMPHONY_MANAGER_AUTHORITY" => path,
      "SYMPHONY_MANAGER_LEASE" => "fixture-lease",
      "SYMPHONY_MANAGER_URL" => "http://127.0.0.1:4911",
      "SYMPHONY_PROJECT_ID" => "fixture-project"
    })
  end

  defp write_grant(path, overrides \\ %{}) do
    grant = %{"project" => "fixture-project", "lease" => "fixture-lease", "owner" => "symphony", "phase" => "active"}
    File.write!(path, Jason.encode!(Map.merge(grant, overrides)))
    File.chmod!(path, 0o600)
  end
end
