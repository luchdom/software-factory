defmodule SymphonyElixir.ExternalProjectControl do
  @moduledoc """
  Reads the external controller's public status and submits revision-bound project controls.
  The verified profile selects the project. Browser parameters cannot select a socket or project.
  """

  alias SymphonyElixir.{Config, OperatorScope}

  @socket_options [:binary, active: false, packet: :line, packet_size: 65_536]
  @timeout 450
  @command_timeout 5_000
  @uuid ~r/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i

  @spec project(String.t() | :memory | nil) :: {:ok, String.t()} | {:error, :scope_unavailable}
  def project(scope) do
    with {:ok, %{kind: :profile, id: ^scope, profile_id: project}} <- OperatorScope.current(),
         true <- Config.launched_project_id() in [nil, project] do
      {:ok, project}
    else
      _ -> {:error, :scope_unavailable}
    end
  end

  @spec status(String.t()) :: {:ok, map()} | {:error, atom()}
  def status(project), do: request(project, %{"action" => "status"}, @timeout)

  @spec command(String.t(), String.t(), non_neg_integer(), String.t() | nil) :: {:ok, map()} | {:error, atom()}
  def command(scope, action, revision, run) do
    with true <- Config.external_observer?(),
         {:ok, project} <- project(scope),
         true <- is_integer(revision) and revision >= 0 and valid_target?(action, run) do
      fields = %{"action" => action, "revision" => revision, "requestId" => request_id()}
      request(project, if(run, do: Map.put(fields, "run", run), else: fields), @command_timeout)
    else
      _ -> {:error, :stale_target}
    end
  end

  @spec move_to_todo(String.t(), non_neg_integer(), map()) :: :ok | {:error, atom()}
  def move_to_todo(scope, revision, item) do
    with true <- is_integer(revision) and revision >= 0,
         true <- OperatorScope.public_id?(item.id) and OperatorScope.public_id?(item.identifier) and OperatorScope.public_id?(item.revision),
         {:ok, project} <- project(scope) do
      request_move(project, revision, item)
    else
      _ -> {:error, :stale_target}
    end
  end

  defp request_move(project, revision, item) do
    fields = %{
      "action" => "move-to-todo",
      "revision" => revision,
      "requestId" => request_id(),
      "issue" => %{"id" => item.id, "identifier" => item.identifier, "revision" => item.revision}
    }

    issue_id = item.id

    case request(project, fields, 65_000) do
      {:ok, %{moved_issue: ^issue_id}} -> :ok
      {:ok, _} -> {:error, :controller_refused}
      error -> error
    end
  end

  defp valid_target?(action, nil), do: action in ["pause", "resume"]
  defp valid_target?(action, run) when is_binary(run), do: action in ["stop", "resume-run"] and Regex.match?(@uuid, run)
  defp valid_target?(_, _), do: false

  defp request_id do
    random = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    <<a::binary-8, b::binary-4, _::8, c::binary-3, _::8, d::binary-3, e::binary>> = random
    "#{a}-#{b}-4#{c}-8#{d}-#{e}"
  end

  defp request(project, fields, timeout) do
    path = Config.project_control_socket()

    with true <- private_socket?(path),
         {:ok, socket} <- :gen_tcp.connect({:local, String.to_charlist(path)}, 0, @socket_options, @timeout) do
      try do
        message = Map.merge(fields, %{"v" => 1, "project" => project})

        with :ok <- :gen_tcp.send(socket, [Jason.encode!(message), "\n"]),
             {:ok, line} <- :gen_tcp.recv(socket, 0, timeout),
             {:ok, reply} <- Jason.decode(line) do
          decode(reply, project)
        else
          _ -> {:error, :operator_call_unconfirmed}
        end
      after
        :gen_tcp.close(socket)
      end
    else
      _ -> {:error, :controller_unavailable}
    end
  end

  defp private_socket?(path) when is_binary(path) do
    with :absolute <- Path.type(path),
         {:ok, %{uid: uid}} <- File.stat(System.user_home!()),
         {:ok, %{type: :directory, mode: dir_mode, uid: ^uid}} <- File.lstat(Path.dirname(path)),
         true <- Bitwise.band(dir_mode, 0o077) == 0,
         {:ok, %{mode: mode, uid: ^uid}} <- File.lstat(path) do
      Bitwise.band(mode, 0o170077) == 0o140000
    else
      _ -> false
    end
  end

  defp private_socket?(_), do: false

  defp decode(%{"ok" => true, "project" => project, "owner" => "external", "intake" => intake, "revision" => rev, "run" => run, "nextAction" => next} = reply, project)
       when intake in ["enabled", "paused"] and is_integer(rev) and rev >= 0 and is_binary(next) do
    with selected when is_boolean(selected) <- Map.get(reply, "selected", true),
         {:ok, run} <- run_status(run) do
      status = %{available: true, selected: selected, intake: intake, revision: rev, run: run, next_action: next}
      status = if reply["boardMove"] == true, do: Map.put(status, :board_move, true), else: status
      moved = reply["movedIssue"]
      {:ok, if(OperatorScope.public_id?(moved), do: Map.put(status, :moved_issue, moved), else: status)}
    else
      _ -> {:error, :invalid_controller_status}
    end
  end

  defp decode(%{"ok" => false, "project" => project, "error" => "board_move_unconfirmed"}, project), do: {:error, :board_move_unconfirmed}
  defp decode(%{"ok" => false, "error" => _}, _), do: {:error, :controller_refused}
  defp decode(_, _), do: {:error, :invalid_controller_status}

  defp run_status(nil), do: {:ok, nil}

  defp run_status(%{"id" => id, "issue" => issue, "phase" => phase, "stage" => stage, "role" => role, "summary" => summary, "held" => held} = run)
       when is_binary(id) and is_boolean(held) do
    active = Map.get(run, "active", true)
    valid? = Regex.match?(@uuid, id) and OperatorScope.public_id?(issue) and is_boolean(active)
    fields = [phase, stage, role, summary]

    if valid? and Enum.all?(fields, &is_binary/1) do
      view = %{phase: phase, stage: stage, role: role, summary: summary, active: active, held: held}
      {:ok, Map.merge(view, %{id: id, issue: issue})}
    else
      {:error, :invalid_controller_status}
    end
  end

  defp run_status(_), do: {:error, :invalid_controller_status}
end
