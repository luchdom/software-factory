# Modified for Software Factory.

defmodule SymphonyElixir.Codex.AppServer do
  @moduledoc """
  Minimal client for the Codex app-server JSON-RPC 2.0 stream over stdio.
  """

  require Logger
  alias SymphonyElixir.Codex.{DynamicTool, RuntimeStream}
  alias SymphonyElixir.{Config, PathSafety, Project, SSH, WorkflowReporting}

  @initialize_id 1
  @thread_start_id 2
  @turn_start_id 3
  @review_config_id 4
  @review_mcp_status_id 5
  @port_line_bytes 1_048_576
  @max_stream_log_bytes 1_000
  @action_requests ~w(
    item/commandExecution/requestApproval
    item/fileChange/requestApproval
    item/permissions/requestApproval
    item/tool/call
    item/tool/requestUserInput
    applyPatchApproval
    execCommandApproval
  )
  @terminal_notifications ~w(turn/completed turn/failed turn/cancelled)

  @type session :: %{
          port: port(),
          metadata: map(),
          read_timeout_ms: pos_integer(),
          turn_timeout_ms: pos_integer(),
          approval_policy: String.t() | map(),
          auto_approve_requests: boolean(),
          thread_sandbox: String.t(),
          turn_sandbox_policy: map(),
          thread_id: String.t(),
          workspace: Path.t(),
          worker_host: String.t() | nil,
          dynamic_tool_binding: map(),
          project: map() | nil,
          project_context: map() | nil,
          port_generation: String.t(),
          runtime: (tuple() -> term()) | nil,
          reporting?: boolean(),
          supported?: boolean(),
          reply_handle: String.t() | nil
        }

  @spec run(Path.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(workspace, prompt, issue, opts \\ []) do
    with {:ok, session} <- start_session(workspace, Keyword.put(opts, :issue, issue)) do
      try do
        run_turn(session, prompt, issue, opts)
      after
        stop_session(session)
      end
    end
  end

  @doc """
  Opens a thread with the admitted worker's captured settings and workspace root
  when supplied. The session keeps its protocol and turn timeouts until it closes.
  """
  @spec start_session(Path.t(), keyword()) :: {:ok, session()} | {:error, term()}
  def start_session(workspace, opts \\ []) do
    settings = Keyword.get_lazy(opts, :settings, &Config.settings!/0)
    codex = settings.codex
    worker_host = Keyword.get(opts, :worker_host)
    tools = tool_binding(settings, opts)

    with {:ok, expanded_workspace, policies, context} <- session_context(workspace, worker_host, settings, opts),
         {:ok, port} <- start_port(expanded_workspace, worker_host, tools, codex.command) do
      session = %{
        port: port,
        project: settings.project,
        read_timeout_ms: codex.read_timeout_ms,
        turn_timeout_ms: codex.turn_timeout_ms
      }

      start_bound_session(session, expanded_workspace, worker_host, policies, context, tools, opts)
    end
  end

  defp start_bound_session(%{port: port} = session, workspace, worker_host, policies, context, tools, opts) do
    generation = WorkflowReporting.id()
    runtime = opts[:runtime]
    definition = if is_function(runtime, 1), do: opts[:report_definition]
    if is_function(runtime, 1), do: RuntimeStream.open(port, runtime)

    with {:ok, thread, supported?, reporting?} <- do_start_session(session, workspace, policies, tools, definition),
         :ok <- available_for_successor(reporting?, opts[:require_report]),
         true <- WorkflowReporting.protocol_id?(thread),
         binding = {:root, context, workspace, generation, thread, supported?, reporting?, port},
         {:ok, handle} <- bind_runtime(runtime, binding) do
      {:ok,
       Map.merge(session, %{
         port_generation: generation,
         metadata: Map.put(port_metadata(port, worker_host), :port_generation, generation),
         approval_policy: policies.approval_policy,
         auto_approve_requests: policies.approval_policy == "never" and !Map.get(policies, :restrict_external_tools, false),
         thread_sandbox: policies.thread_sandbox,
         turn_sandbox_policy: policies.turn_sandbox_policy,
         thread_id: thread,
         workspace: workspace,
         worker_host: worker_host,
         dynamic_tool_binding: tools,
         project_context: context,
         reporting?: reporting?,
         supported?: supported?,
         reply_handle: handle,
         runtime: runtime
       })}
    else
      false ->
        close_session_port(port)
        {:error, :invalid_thread_id}

      {:error, _} = error ->
        close_session_port(port)
        error
    end
  end

  defp available_for_successor(false, true), do: {:error, :reporting_unavailable_for_successor}
  defp available_for_successor(_enabled, _required), do: :ok

  defp bind_runtime(nil, {:root, _, _, _, _, _, _, _}), do: {:ok, nil}
  defp bind_runtime(nil, _event), do: :ok
  defp bind_runtime(runtime, event), do: runtime.(event)

  @spec run_turn(session(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_turn(
        %{
          port: port,
          metadata: metadata,
          auto_approve_requests: auto_approve_requests,
          thread_id: thread_id,
          dynamic_tool_binding: dynamic_tool_binding
        } = session,
        prompt,
        issue,
        opts \\ []
      ) do
    on_message = Keyword.get(opts, :on_message, &default_on_message/1)

    default_executor = &DynamicTool.execute(&1, &2, dynamic_tool_binding, issue: issue)

    tool_executor =
      if match?(%{project_context: %{"delivery" => _}}, session),
        do: default_executor,
        else: Keyword.get(opts, :tool_executor, default_executor)

    result =
      with :ok <- verify_turn_binding(session, issue),
           request_id = turn_request_id(port, session.supported?),
           {:ok, turn_id} <- start_turn(session, prompt, issue, request_id),
           :ok <- bind_runtime(session.runtime, {:turn, session.port_generation, thread_id, turn_id}) do
        {:ok, turn_id}
      end

    case result do
      {:ok, turn_id} ->
        session_id = "#{thread_id}-#{turn_id}"
        Logger.info("Codex session started for #{issue_context(issue)} session_id=#{session_id}")

        emit_message(
          on_message,
          :session_started,
          %{
            session_id: session_id,
            thread_id: thread_id,
            turn_id: turn_id
          },
          metadata
        )

        completion = await_current_turn(session, on_message, tool_executor, auto_approve_requests, thread_id, turn_id)

        case completion do
          {:ok, result} ->
            Logger.info("Codex session completed for #{issue_context(issue)} session_id=#{session_id}")

            {:ok,
             %{
               result: result,
               session_id: session_id,
               thread_id: thread_id,
               turn_id: turn_id
             }}

          {:error, reason} ->
            error = error_class(reason)
            Logger.warning("Codex session ended for #{issue_context(issue)} session_id=#{session_id} error=#{error}")
            notify_port_loss(session, thread_id, turn_id, error)

            emit_message(
              on_message,
              :turn_ended_with_error,
              %{
                session_id: session_id,
                thread_id: thread_id,
                turn_id: turn_id,
                reason: reason
              },
              metadata
            )

            {:error, reason}
        end

      {:error, reason} ->
        Logger.error("Codex session failed for #{issue_context(issue)}: #{inspect(error_class(reason))}")
        emit_message(on_message, :startup_failed, %{reason: reason}, metadata)
        {:error, reason}
    end
  end

  defp notify_port_loss(session, thread_id, turn_id, error) do
    if RuntimeStream.bound?(session.port), do: stop_port(session.port)
    bind_runtime(session.runtime, {:port_loss, session.port_generation, thread_id, turn_id, error})
  end

  @spec stop_session(session()) :: :ok
  def stop_session(%{port: port}) when is_port(port), do: close_session_port(port)

  defp close_session_port(port) do
    RuntimeStream.close(port)
    Process.delete({__MODULE__, port, :next_turn_request})
    stop_port(port)
  end

  @doc false
  @spec read_agent_threads(session(), [String.t()]) :: {:ok, [map()]} | {:error, atom()}
  def read_agent_threads(%{port: port} = session, ids) when is_list(ids) and length(ids) <= 8 do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, threads} ->
      send_message(port, %{"id" => 6, "method" => "thread/read", "params" => %{"threadId" => id, "includeTurns" => false}})

      case await_response(session, 6) do
        {:ok, %{"thread" => thread}} ->
          metadata = Map.take(thread, ["id", "agentRole", "parentThreadId", "source"])
          {:cont, {:ok, [metadata | threads]}}

        _ ->
          {:halt, {:error, :specialist_metadata_unavailable}}
      end
    end)
  end

  def read_agent_threads(_session, _ids), do: {:error, :too_many_specialist_threads}

  defp tool_binding(settings, opts) do
    binding = Keyword.get_lazy(opts, :tracker_binding, fn -> DynamicTool.bind(settings) end)

    cond do
      !binding.project_mode -> %{binding | tool_specs: Keyword.get(opts, :tool_specs, binding.tool_specs)}
      opts[:read_only] -> %{binding | tool_specs: Enum.filter(Keyword.get(opts, :tool_specs, []), &(Map.get(&1, :name, &1["name"]) == "queue_review_result"))}
      true -> binding
    end
  end

  defp session_context(workspace, worker_host, settings, opts) do
    case settings.project do
      nil ->
        with {:ok, workspace} <- validate_workspace_cwd(workspace, worker_host, opts),
             {:ok, policies} <- session_policies(workspace, worker_host, settings, opts) do
          {:ok, workspace, policies, nil}
        end

      project when is_nil(worker_host) ->
        if opts[:read_only],
          do: project_review_context(project, workspace),
          else: project_issue_context(project, workspace, opts[:issue])

      _project ->
        {:error, :remote_project_workspaces_unsupported}
    end
  end

  defp project_review_context(project, workspace) do
    expected = Path.join(project["state_root"], ".symphony/queue-review")

    if workspace == expected and PathSafety.canonicalize(workspace) == {:ok, expected} and File.dir?(expected) do
      {:ok, workspace, read_only_policies(), %{"review_workspace" => expected}}
    else
      {:error, :unregistered_project_review_workspace}
    end
  end

  defp project_issue_context(project, workspace, %{id: id, identifier: identifier} = issue)
       when is_binary(id) and is_binary(identifier) do
    with {:ok, registration} <- Project.inspect_issue(issue, project),
         true <- registration["workspace"] == workspace do
      roots = [workspace, registration["artifact_folder"]]

      policies = %{
        approval_policy: "never",
        thread_sandbox: "workspace-write",
        turn_sandbox_policy: %{
          "type" => "workspaceWrite",
          "writableRoots" => roots,
          "networkAccess" => false,
          "excludeTmpdirEnvVar" => true,
          "excludeSlashTmp" => true
        },
        config: %{
          "sandbox_workspace_write" => %{
            "writable_roots" => roots,
            "network_access" => false,
            "exclude_tmpdir_env_var" => true,
            "exclude_slash_tmp" => true
          }
        },
        restrict_external_tools: true
      }

      public_project = Map.take(project, ~w(id name repository repository_key linear_project base_branch guidance))
      {:ok, workspace, policies, %{"project" => public_project, "delivery" => registration}}
    else
      false -> {:error, :project_workspace_mismatch}
      {:error, _} = error -> error
    end
  end

  defp project_issue_context(_project, _workspace, _issue), do: {:error, :project_issue_identity_required}

  defp verify_turn_binding(%{project: project, project_context: %{"delivery" => binding}}, issue) do
    with %{id: id, identifier: key} <- issue,
         true <- id == binding["issue_id"] and key == binding["identifier"],
         {:ok, current} <- Project.inspect_issue(issue, project),
         true <- current == binding do
      :ok
    else
      _ -> {:error, :project_turn_registration_changed}
    end
  end

  defp verify_turn_binding(%{project_context: %{"review_workspace" => path}}, %{id: "queue-review"}) do
    if PathSafety.canonicalize(path) == {:ok, path} and File.dir?(path), do: :ok, else: {:error, :unregistered_project_review_workspace}
  end

  defp verify_turn_binding(%{project_context: %{"review_workspace" => _path}}, _issue), do: {:error, :project_review_issue_mismatch}
  defp verify_turn_binding(_session, _issue), do: :ok

  defp validate_workspace_cwd(workspace, nil, opts) when is_binary(workspace) do
    expanded_workspace = Path.expand(workspace)
    expanded_root = Keyword.get_lazy(opts, :workspace_root, &Config.local_workspace_root/0)
    expanded_root_prefix = expanded_root <> "/"

    with {:ok, canonical_workspace} <- PathSafety.canonicalize(expanded_workspace),
         {:ok, canonical_root} <- PathSafety.canonicalize(expanded_root) do
      canonical_root_prefix = canonical_root <> "/"

      cond do
        canonical_workspace == canonical_root ->
          {:error, {:invalid_workspace_cwd, :workspace_root, canonical_workspace}}

        String.starts_with?(canonical_workspace <> "/", canonical_root_prefix) ->
          {:ok, canonical_workspace}

        String.starts_with?(expanded_workspace <> "/", expanded_root_prefix) ->
          {:error, {:invalid_workspace_cwd, :symlink_escape, expanded_workspace, canonical_root}}

        true ->
          {:error, {:invalid_workspace_cwd, :outside_workspace_root, canonical_workspace, canonical_root}}
      end
    else
      {:error, {:path_canonicalize_failed, path, reason}} ->
        {:error, {:invalid_workspace_cwd, :path_unreadable, path, reason}}
    end
  end

  defp validate_workspace_cwd(workspace, worker_host, _opts)
       when is_binary(workspace) and is_binary(worker_host) do
    cond do
      String.trim(workspace) == "" ->
        {:error, {:invalid_workspace_cwd, :empty_remote_workspace, worker_host}}

      String.contains?(workspace, ["\n", "\r", <<0>>]) ->
        {:error, {:invalid_workspace_cwd, :invalid_remote_workspace, worker_host, workspace}}

      true ->
        {:ok, workspace}
    end
  end

  defp start_port(workspace, nil, dynamic_tool_binding, command) do
    executable = System.find_executable("bash")

    if is_nil(executable) do
      {:error, :bash_not_found}
    else
      port =
        Port.open(
          {:spawn_executable, String.to_charlist(executable)},
          [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: [~c"-lc", String.to_charlist(local_launch_command(dynamic_tool_binding, command))],
            cd: String.to_charlist(workspace),
            env: tracker_secret_port_env(dynamic_tool_binding),
            line: @port_line_bytes
          ]
        )

      {:ok, port}
    end
  end

  defp start_port(workspace, worker_host, dynamic_tool_binding, command) when is_binary(worker_host) do
    remote_command = remote_launch_command(workspace, dynamic_tool_binding, command)
    SSH.start_port(worker_host, remote_command, line: @port_line_bytes)
  end

  defp local_launch_command(dynamic_tool_binding, command) do
    [
      tracker_secret_unset_command(dynamic_tool_binding),
      "exec #{command}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" && ")
  end

  defp remote_launch_command(workspace, dynamic_tool_binding, command) when is_binary(workspace) do
    [
      "cd #{shell_escape(workspace)}",
      tracker_secret_unset_command(dynamic_tool_binding),
      "exec #{command}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" && ")
  end

  defp tracker_secret_port_env(dynamic_tool_binding) do
    dynamic_tool_binding.secret_environment_names
    |> valid_environment_names()
    |> Enum.map(fn name -> {String.to_charlist(name), false} end)
  end

  defp tracker_secret_unset_command(dynamic_tool_binding) do
    case dynamic_tool_binding.secret_environment_names |> valid_environment_names() do
      [] -> nil
      names -> "unset " <> Enum.join(names, " ")
    end
  end

  defp valid_environment_names(names) do
    Enum.filter(names, fn name ->
      is_binary(name) and String.match?(name, ~r/^[A-Za-z_][A-Za-z0-9_]*$/)
    end)
  end

  defp port_metadata(port, worker_host) when is_port(port) do
    base_metadata =
      case :erlang.port_info(port, :os_pid) do
        {:os_pid, os_pid} ->
          %{codex_app_server_pid: to_string(os_pid)}

        _ ->
          %{}
      end

    case worker_host do
      host when is_binary(host) -> Map.put(base_metadata, :worker_host, host)
      _ -> base_metadata
    end
  end

  defp send_initialize(%{port: port} = session) do
    payload = %{
      "method" => "initialize",
      "id" => @initialize_id,
      "params" => %{
        "capabilities" => %{
          "experimentalApi" => true
        },
        "clientInfo" => %{
          "name" => "symphony-orchestrator",
          "title" => "Symphony Orchestrator",
          "version" => "0.1.0"
        }
      }
    }

    send_message(port, payload)

    with {:ok, response} <- await_response(session, @initialize_id) do
      send_message(port, %{"method" => "initialized", "params" => %{}})
      {:ok, reporting_supported?(response)}
    end
  end

  defp session_policies(workspace, worker_host, settings, opts) do
    if Keyword.get(opts, :read_only, false) do
      {:ok, read_only_policies()}
    else
      Config.codex_runtime_settings(workspace, settings: settings, remote: is_binary(worker_host))
    end
  end

  defp read_only_policies do
    %{approval_policy: "never", thread_sandbox: "read-only", turn_sandbox_policy: %{"type" => "readOnly"}, restrict_external_tools: true}
  end

  defp do_start_session(session, workspace, policies, tools, definition) do
    with {:ok, supported?} <- send_initialize(session),
         {:ok, policies} <- restrict_external_tools(session, workspace, policies),
         reporting? = supported? and is_map(definition),
         {:ok, thread, registered?} <- start_reporting_thread(session, workspace, policies, tools, reporting?),
         :ok <- verify_external_tools(session, thread, policies) do
      {:ok, thread, supported?, registered?}
    end
  end

  defp reporting_supported?(%{"userAgent" => agent}) when is_binary(agent),
    do: Regex.match?(~r/\A(?:symphony-orchestrator|Codex Desktop|codex_cli_rs|codex-cli)\/0\.169\.0(?:\s|\z)/, agent)

  defp reporting_supported?(_), do: false

  defp start_reporting_thread(session, workspace, policies, tools, report?) do
    effective = if report?, do: %{tools | tool_specs: tools.tool_specs ++ [DynamicTool.report_spec()]}, else: tools

    case start_thread(session, workspace, policies, effective) do
      {:ok, thread} ->
        {:ok, thread, report?}

      {:error, {:response_error, %{"code" => code}}} when report? and code in [-32_601, -32_602] ->
        with {:ok, thread} <- start_thread(session, workspace, policies, tools), do: {:ok, thread, false}

      {:error, _} = error ->
        error
    end
  end

  defp restrict_external_tools(%{port: port} = session, workspace, %{restrict_external_tools: true} = policies) do
    send_message(port, %{"id" => @review_config_id, "method" => "config/read", "params" => %{"cwd" => workspace, "includeLayers" => false}})

    case await_response(session, @review_config_id) do
      {:ok, %{"config" => config}} when is_map(config) ->
        disabled = fn values -> Map.new(Map.keys(values || %{}), &{&1, %{"enabled" => false}}) end

        overrides = %{
          "mcp_servers" => disabled.(config["mcp_servers"]),
          "plugins" => disabled.(config["plugins"]),
          "features" => %{"apps" => false, "browser_use" => false, "browser_use_external" => false, "computer_use" => false},
          "web_search" => "disabled"
        }

        {:ok, Map.update(policies, :config, overrides, &Map.merge(&1, overrides))}

      _ ->
        {:error, :review_tool_configuration_unavailable}
    end
  end

  defp restrict_external_tools(_session, _workspace, policies), do: {:ok, policies}

  defp verify_external_tools(%{port: port} = session, thread_id, %{restrict_external_tools: true}) do
    send_message(port, %{"id" => @review_mcp_status_id, "method" => "mcpServerStatus/list", "params" => %{"threadId" => thread_id, "limit" => 100, "detail" => "full"}})

    case await_response(session, @review_mcp_status_id) do
      {:ok, %{"data" => servers, "nextCursor" => nil}} when is_list(servers) ->
        if Enum.all?(servers, &(Map.get(&1, "tools", %{}) in [%{}, []])), do: :ok, else: {:error, :review_external_tools_still_enabled}

      _ ->
        {:error, :review_tool_inventory_unavailable}
    end
  end

  defp verify_external_tools(_session, _thread_id, _policies), do: :ok

  defp start_thread(
         %{port: port} = session,
         workspace,
         %{approval_policy: approval_policy, thread_sandbox: thread_sandbox} = policies,
         dynamic_tool_binding
       ) do
    send_message(port, %{
      "method" => "thread/start",
      "id" => @thread_start_id,
      "params" =>
        Map.merge(
          %{
            "approvalPolicy" => approval_policy,
            "sandbox" => thread_sandbox,
            "cwd" => workspace,
            "dynamicTools" => dynamic_tool_binding.tool_specs
          },
          if(Map.has_key?(policies, :config), do: %{"config" => policies.config}, else: %{})
        )
    })

    case await_response(session, @thread_start_id) do
      {:ok, %{"thread" => thread_payload}} ->
        case thread_payload do
          %{"id" => thread_id} -> {:ok, thread_id}
          _ -> {:error, {:invalid_thread_payload, thread_payload}}
        end

      other ->
        other
    end
  end

  defp turn_request_id(_port, false), do: @turn_start_id

  defp turn_request_id(port, true) do
    key = {__MODULE__, port, :next_turn_request}
    request_id = Process.get(key, @turn_start_id)
    Process.put(key, if(request_id == @turn_start_id, do: 100, else: request_id + 1))
    request_id
  end

  defp start_turn(session, prompt, issue, request_id) do
    send_message(session.port, %{
      "method" => "turn/start",
      "id" => request_id,
      "params" => %{
        "threadId" => session.thread_id,
        "input" => [
          %{
            "type" => "text",
            "text" => prompt
          }
        ],
        "cwd" => session.workspace,
        "title" => "#{issue.identifier}: #{issue.title}",
        "approvalPolicy" => session.approval_policy,
        "sandboxPolicy" => session.turn_sandbox_policy
      }
    })

    case await_response(session, request_id) do
      {:ok, %{"turn" => %{"id" => turn_id}}} -> {:ok, turn_id}
      other -> other
    end
  end

  defp await_current_turn(%{turn_timeout_ms: timeout} = session, on_message, tool_executor, auto_approve_requests, thread_id, turn_id) do
    Process.put({__MODULE__, :active_turn}, {thread_id, turn_id, session.supported?})

    RuntimeStream.during_turn(session, turn_id, timeout, fn ->
      receive_loop(session.port, on_message, timeout, "", tool_executor, auto_approve_requests)
    end)
  after
    Process.delete({__MODULE__, :active_turn})
  end

  defp receive_loop(port, on_message, timeout_ms, pending_line, tool_executor, auto_approve_requests) do
    case RuntimeStream.remaining(port, timeout_ms) do
      0 ->
        {:error, :turn_timeout}

      remaining ->
        case RuntimeStream.pop(port) do
          nil ->
            read_turn_line(port, on_message, timeout_ms, remaining, pending_line, tool_executor, auto_approve_requests)

          raw ->
            handle_incoming(port, on_message, raw, timeout_ms, tool_executor, auto_approve_requests)
        end
    end
  end

  defp read_turn_line(port, on_message, timeout_ms, remaining, pending_line, tool_executor, auto_approve_requests) do
    bound? = RuntimeStream.bound?(port)

    receive do
      {^port, {:data, {:eol, chunk}}} ->
        complete_line = pending_line <> to_string(chunk)
        handle_incoming(port, on_message, complete_line, timeout_ms, tool_executor, auto_approve_requests)

      {^port, {:data, {:noeol, chunk}}} ->
        receive_loop(
          port,
          on_message,
          timeout_ms,
          pending_line <> to_string(chunk),
          tool_executor,
          auto_approve_requests
        )

      {:symphony_owner_reply, generation, turn, call, receipt} ->
        RuntimeStream.deliver(port, generation, turn, call, receipt)
        receive_loop(port, on_message, timeout_ms, pending_line, tool_executor, auto_approve_requests)

      {[:alias | reference], _result} = reply when bound? and is_reference(reference) ->
        RuntimeStream.receive_response(port, reply)
        receive_loop(port, on_message, timeout_ms, pending_line, tool_executor, auto_approve_requests)

      {:DOWN, reference, :process, _pid, _reason} = reply when bound? and is_reference(reference) ->
        RuntimeStream.receive_response(port, reply)
        receive_loop(port, on_message, timeout_ms, pending_line, tool_executor, auto_approve_requests)

      {^port, {:exit_status, status}} ->
        {:error, {:port_exit, status}}
    after
      remaining ->
        {:error, :turn_timeout}
    end
  end

  defp handle_incoming(port, on_message, data, timeout_ms, tool_executor, auto_approve_requests) do
    payload_string = to_string(data)

    decoded = Jason.decode(payload_string)

    if intercept_incoming(port, decoded) == :handled do
      receive_loop(port, on_message, timeout_ms, "", tool_executor, auto_approve_requests)
    else
      handle_turn_frame(port, on_message, decoded, payload_string, timeout_ms, tool_executor, auto_approve_requests)
    end
  end

  defp intercept_incoming(port, decoded) do
    case RuntimeStream.dispatch(port, decoded) do
      :handled -> :handled
      :pass -> reject_outside_request(port, decoded)
    end
  end

  defp reject_outside_request(port, {:ok, %{"id" => id, "method" => method} = payload}) do
    if strict_turn?() do
      reject_scoped_request(port, id, method, payload)
    else
      :pass
    end
  end

  defp reject_outside_request(_port, _decoded), do: :pass

  defp reject_scoped_request(port, id, method, payload) when is_integer(id) or (is_binary(id) and byte_size(id) in 1..128) do
    if reject_action?(method, payload) do
      send_message(port, %{"id" => id, "error" => %{"code" => -32_000, "message" => "Request is outside the active coordinator turn"}})
      :handled
    else
      :pass
    end
  end

  defp reject_scoped_request(_port, _invalid_id, _method, _payload), do: :handled

  defp reject_action?(method, _payload) when method in @terminal_notifications, do: true

  defp reject_action?("mcpServer/elicitation/request", %{"params" => %{"threadId" => thread} = params}) do
    {active_thread, active_turn, true} = active_turn()
    thread != active_thread or (not is_nil(params["turnId"]) and params["turnId"] != active_turn)
  end

  defp reject_action?(method, payload) do
    (method in @action_requests or needs_input?(method, payload)) and not current_action?(payload)
  end

  defp current_action?(%{"params" => %{"threadId" => thread, "turnId" => turn}}) do
    match?({^thread, ^turn, true}, active_turn())
  end

  defp current_action?(_payload), do: false

  defp handle_turn_frame(port, on_message, decoded, payload_string, timeout_ms, tool_executor, auto_approve_requests) do
    case scope_turn_message(decoded) do
      {:other_turn, payload} ->
        emit_turn_event(on_message, :notification, payload, payload_string, port, payload)
        receive_loop(port, on_message, timeout_ms, "", tool_executor, auto_approve_requests)

      {:ok, %{"method" => "turn/completed"} = payload} ->
        {event, result} = completed_turn_result(payload)
        emit_turn_event(on_message, event, payload, payload_string, port, payload)
        RuntimeStream.settle(port)
        result

      {:ok, %{"method" => "turn/failed", "params" => _} = payload} ->
        emit_turn_event(
          on_message,
          :turn_failed,
          payload,
          payload_string,
          port,
          Map.get(payload, "params")
        )

        RuntimeStream.settle(port)
        {:error, {:turn_failed, Map.get(payload, "params")}}

      {:ok, %{"method" => "turn/cancelled", "params" => _} = payload} ->
        emit_turn_event(
          on_message,
          :turn_cancelled,
          payload,
          payload_string,
          port,
          Map.get(payload, "params")
        )

        RuntimeStream.settle(port)
        {:error, {:turn_cancelled, Map.get(payload, "params")}}

      {:ok, %{"method" => method} = payload}
      when is_binary(method) ->
        handle_turn_method(
          port,
          on_message,
          payload,
          payload_string,
          method,
          timeout_ms,
          tool_executor,
          auto_approve_requests
        )

      {:ok, payload} ->
        emit_message(
          on_message,
          :other_message,
          %{
            payload: payload,
            raw: payload_string
          },
          metadata_from_message(port, payload)
        )

        receive_loop(port, on_message, timeout_ms, "", tool_executor, auto_approve_requests)

      {:error, _reason} ->
        note_malformed_frame(port, on_message, payload_string)
        receive_loop(port, on_message, timeout_ms, "", tool_executor, auto_approve_requests)
    end
  end

  defp note_malformed_frame(port, on_message, payload) do
    unless RuntimeStream.bound?(port), do: log_non_json_stream_line(payload, "turn stream")

    if protocol_message_candidate?(payload) do
      emit_message(on_message, :malformed, %{payload: payload, raw: payload}, metadata_from_message(port, nil))
    end
  end

  defp scope_turn_message({:ok, %{"method" => method} = payload} = decoded) do
    lifecycle = method in @terminal_notifications or needs_input?(method, payload)

    if !Map.has_key?(payload, "id") and lifecycle and different_turn?(payload, strict_turn?()),
      do: {:other_turn, payload},
      else: decoded
  end

  defp scope_turn_message(decoded), do: decoded

  defp different_turn?(%{"params" => params}, strict?) when is_map(params) do
    {active_thread, active_turn, _} = active_turn()

    turn_id =
      case params["turn"] do
        %{"id" => id} -> id
        _ -> params["turnId"]
      end

    if strict? do
      params["threadId"] != active_thread or turn_id != active_turn
    else
      different_id?(active_thread, params["threadId"]) or different_id?(active_turn, turn_id)
    end
  end

  defp different_turn?(_payload, strict?), do: strict?
  defp different_id?(active, provided), do: is_binary(active) and is_binary(provided) and active != provided

  defp active_turn, do: Process.get({__MODULE__, :active_turn}, {nil, nil, false})

  defp strict_turn?, do: match?({_, _, true}, active_turn())

  defp completed_turn_result(%{"params" => %{"turn" => %{"status" => "failed"}} = params}),
    do: {:turn_failed, {:error, {:turn_failed, safe_turn_failure(params)}}}

  defp completed_turn_result(%{"params" => %{"turn" => %{"status" => "interrupted"}} = params}),
    do: {:turn_cancelled, {:error, {:turn_cancelled, safe_turn_failure(params)}}}

  defp completed_turn_result(_payload), do: {:turn_completed, {:ok, :turn_completed}}

  defp safe_turn_failure(params) do
    %{thread_id: params["threadId"], turn: Map.take(params["turn"], ["id", "status"])}
  end

  defp emit_turn_event(on_message, event, payload, payload_string, port, payload_details) do
    emit_message(
      on_message,
      event,
      %{
        payload: payload,
        raw: payload_string,
        details: payload_details
      },
      metadata_from_message(port, payload)
    )
  end

  defp handle_turn_method(
         port,
         on_message,
         payload,
         payload_string,
         method,
         timeout_ms,
         tool_executor,
         auto_approve_requests
       ) do
    metadata = metadata_from_message(port, payload)

    case maybe_handle_approval_request(
           port,
           method,
           payload,
           payload_string,
           on_message,
           metadata,
           tool_executor,
           auto_approve_requests
         ) do
      :input_required ->
        emit_message(
          on_message,
          :turn_input_required,
          %{payload: payload, raw: payload_string},
          metadata
        )

        {:error, {:turn_input_required, payload}}

      :approved ->
        receive_loop(port, on_message, timeout_ms, "", tool_executor, auto_approve_requests)

      :approval_required ->
        emit_message(
          on_message,
          :approval_required,
          %{payload: payload, raw: payload_string},
          metadata
        )

        {:error, {:approval_required, payload}}

      :unhandled ->
        if needs_input?(method, payload) do
          emit_message(
            on_message,
            :turn_input_required,
            %{payload: payload, raw: payload_string},
            metadata
          )

          {:error, {:turn_input_required, payload}}
        else
          emit_message(
            on_message,
            :notification,
            %{
              payload: payload,
              raw: payload_string
            },
            metadata
          )

          Logger.debug("Codex notification: #{inspect(method)}")
          receive_loop(port, on_message, timeout_ms, "", tool_executor, auto_approve_requests)
        end
    end
  end

  defp maybe_handle_approval_request(
         port,
         "item/commandExecution/requestApproval",
         %{"id" => id} = payload,
         payload_string,
         on_message,
         metadata,
         _tool_executor,
         auto_approve_requests
       ) do
    approve_or_require(
      port,
      id,
      "acceptForSession",
      payload,
      payload_string,
      on_message,
      metadata,
      auto_approve_requests
    )
  end

  defp maybe_handle_approval_request(
         port,
         "item/tool/call",
         %{"id" => id, "params" => params} = payload,
         payload_string,
         on_message,
         metadata,
         tool_executor,
         _auto_approve_requests
       ) do
    tool_name = tool_call_name(params)
    arguments = tool_call_arguments(params)

    result =
      tool_name
      |> tool_executor.(arguments)
      |> normalize_dynamic_tool_result()

    send_message(port, %{
      "id" => id,
      "result" => result
    })

    event =
      case result do
        %{"success" => true} -> :tool_call_completed
        _ when is_nil(tool_name) -> :unsupported_tool_call
        _ -> :tool_call_failed
      end

    emit_message(on_message, event, %{payload: payload, raw: payload_string}, metadata)

    :approved
  end

  defp maybe_handle_approval_request(
         port,
         "execCommandApproval",
         %{"id" => id} = payload,
         payload_string,
         on_message,
         metadata,
         _tool_executor,
         auto_approve_requests
       ) do
    approve_or_require(
      port,
      id,
      "approved_for_session",
      payload,
      payload_string,
      on_message,
      metadata,
      auto_approve_requests
    )
  end

  defp maybe_handle_approval_request(
         port,
         "applyPatchApproval",
         %{"id" => id} = payload,
         payload_string,
         on_message,
         metadata,
         _tool_executor,
         auto_approve_requests
       ) do
    approve_or_require(
      port,
      id,
      "approved_for_session",
      payload,
      payload_string,
      on_message,
      metadata,
      auto_approve_requests
    )
  end

  defp maybe_handle_approval_request(
         port,
         "item/fileChange/requestApproval",
         %{"id" => id} = payload,
         payload_string,
         on_message,
         metadata,
         _tool_executor,
         auto_approve_requests
       ) do
    approve_or_require(
      port,
      id,
      "acceptForSession",
      payload,
      payload_string,
      on_message,
      metadata,
      auto_approve_requests
    )
  end

  defp maybe_handle_approval_request(
         port,
         "item/tool/requestUserInput",
         %{"id" => id, "params" => params} = payload,
         payload_string,
         on_message,
         metadata,
         _tool_executor,
         auto_approve_requests
       ) do
    maybe_auto_answer_tool_request_user_input(
      port,
      id,
      params,
      payload,
      payload_string,
      on_message,
      metadata,
      auto_approve_requests
    )
  end

  defp maybe_handle_approval_request(
         _port,
         _method,
         _payload,
         _payload_string,
         _on_message,
         _metadata,
         _tool_executor,
         _auto_approve_requests
       ) do
    :unhandled
  end

  defp normalize_dynamic_tool_result(%{"success" => success} = result) when is_boolean(success) do
    output =
      case Map.get(result, "output") do
        existing_output when is_binary(existing_output) -> existing_output
        _ -> dynamic_tool_output(result)
      end

    content_items =
      case Map.get(result, "contentItems") do
        existing_items when is_list(existing_items) -> existing_items
        _ -> dynamic_tool_content_items(output)
      end

    result
    |> Map.put("output", output)
    |> Map.put("contentItems", content_items)
  end

  defp normalize_dynamic_tool_result(result) do
    %{
      "success" => false,
      "output" => inspect(result),
      "contentItems" => dynamic_tool_content_items(inspect(result))
    }
  end

  defp dynamic_tool_output(%{"contentItems" => [%{"text" => text} | _]}) when is_binary(text), do: text
  defp dynamic_tool_output(result), do: Jason.encode!(result, pretty: true)

  defp dynamic_tool_content_items(output) when is_binary(output) do
    [
      %{
        "type" => "inputText",
        "text" => output
      }
    ]
  end

  defp approve_or_require(
         port,
         id,
         decision,
         payload,
         payload_string,
         on_message,
         metadata,
         true
       ) do
    send_message(port, %{"id" => id, "result" => %{"decision" => decision}})

    emit_message(
      on_message,
      :approval_auto_approved,
      %{payload: payload, raw: payload_string, decision: decision},
      metadata
    )

    :approved
  end

  defp approve_or_require(
         _port,
         _id,
         _decision,
         _payload,
         _payload_string,
         _on_message,
         _metadata,
         false
       ) do
    :approval_required
  end

  defp maybe_auto_answer_tool_request_user_input(
         port,
         id,
         params,
         payload,
         payload_string,
         on_message,
         metadata,
         true
       ) do
    case tool_request_user_input_approval_answers(params) do
      {:ok, answers, decision} ->
        send_message(port, %{"id" => id, "result" => %{"answers" => answers}})

        emit_message(
          on_message,
          :approval_auto_approved,
          %{payload: payload, raw: payload_string, decision: decision},
          metadata
        )

        :approved

      :error ->
        :input_required
    end
  end

  defp maybe_auto_answer_tool_request_user_input(
         _port,
         _id,
         _params,
         _payload,
         _payload_string,
         _on_message,
         _metadata,
         false
       ),
       do: :input_required

  defp tool_request_user_input_approval_answers(%{"questions" => questions}) when is_list(questions) do
    answers =
      Enum.reduce_while(questions, %{}, fn question, acc ->
        case tool_request_user_input_approval_answer(question) do
          {:ok, question_id, answer_label} ->
            {:cont, Map.put(acc, question_id, %{"answers" => [answer_label]})}

          :error ->
            {:halt, :error}
        end
      end)

    case answers do
      :error -> :error
      answer_map when map_size(answer_map) > 0 -> {:ok, answer_map, "Approve this Session"}
      _ -> :error
    end
  end

  defp tool_request_user_input_approval_answers(_params), do: :error

  defp tool_request_user_input_approval_answer(%{"id" => question_id, "options" => options})
       when is_binary(question_id) and is_list(options) do
    if String.starts_with?(question_id, "mcp_tool_call_approval_") do
      case tool_request_user_input_approval_option_label(options) do
        nil -> :error
        answer_label -> {:ok, question_id, answer_label}
      end
    else
      :error
    end
  end

  defp tool_request_user_input_approval_answer(_question), do: :error

  defp tool_request_user_input_approval_option_label(options) do
    options
    |> Enum.map(&tool_request_user_input_option_label/1)
    |> Enum.reject(&is_nil/1)
    |> case do
      labels ->
        Enum.find(labels, &(&1 == "Approve this Session")) ||
          Enum.find(labels, &(&1 == "Approve Once")) ||
          Enum.find(labels, &approval_option_label?/1)
    end
  end

  defp tool_request_user_input_option_label(%{"label" => label}) when is_binary(label), do: label
  defp tool_request_user_input_option_label(_option), do: nil

  defp approval_option_label?(label) when is_binary(label) do
    normalized_label =
      label
      |> String.trim()
      |> String.downcase()

    String.starts_with?(normalized_label, "approve") or String.starts_with?(normalized_label, "allow")
  end

  defp await_response(%{port: port, read_timeout_ms: timeout}, request_id) do
    with_timeout_response(port, request_id, timeout, "")
  end

  defp with_timeout_response(port, request_id, timeout_ms, pending_line) do
    receive do
      {^port, {:data, {:eol, chunk}}} ->
        complete_line = pending_line <> to_string(chunk)
        handle_response(port, request_id, complete_line, timeout_ms)

      {^port, {:data, {:noeol, chunk}}} ->
        with_timeout_response(port, request_id, timeout_ms, pending_line <> to_string(chunk))

      {^port, {:exit_status, status}} ->
        {:error, {:port_exit, status}}
    after
      timeout_ms ->
        {:error, :response_timeout}
    end
  end

  defp handle_response(port, request_id, data, timeout_ms) do
    payload = to_string(data)

    case Jason.decode(payload) do
      {:ok, %{"id" => ^request_id, "error" => error}} ->
        {:error, {:response_error, error}}

      {:ok, %{"id" => ^request_id, "result" => result}} ->
        {:ok, result}

      {:ok, %{"id" => ^request_id} = response_payload} ->
        {:error, {:response_error, response_payload}}

      {:ok, %{} = other} ->
        RuntimeStream.buffer(port, other, payload)
        with_timeout_response(port, request_id, timeout_ms, "")

      {:error, _} ->
        unless RuntimeStream.bound?(port), do: log_non_json_stream_line(payload, "response stream")
        with_timeout_response(port, request_id, timeout_ms, "")
    end
  end

  defp log_non_json_stream_line(data, stream_label) do
    text =
      data
      |> to_string()
      |> String.trim()
      |> String.slice(0, @max_stream_log_bytes)

    if text != "" do
      if String.match?(text, ~r/\b(error|warn|warning|failed|fatal|panic|exception)\b/i) do
        Logger.warning("Codex #{stream_label} output: #{text}")
      else
        Logger.debug("Codex #{stream_label} output: #{text}")
      end
    end
  end

  defp protocol_message_candidate?(data) do
    data
    |> to_string()
    |> String.trim_leading()
    |> String.starts_with?("{")
  end

  defp issue_context(%{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end

  defp stop_port(port) when is_port(port) do
    case :erlang.port_info(port) do
      :undefined ->
        :ok

      _ ->
        try do
          Port.close(port)
          :ok
        rescue
          ArgumentError ->
            :ok
        end
    end
  end

  defp emit_message(on_message, event, details, metadata) when is_function(on_message, 1) do
    message = metadata |> Map.merge(details) |> Map.put(:event, event) |> Map.put(:timestamp, DateTime.utc_now())
    on_message.(message)
  end

  defp metadata_from_message(port, payload) do
    metadata = port |> port_metadata(nil) |> maybe_set_usage(payload)

    case payload do
      %{"params" => params} when is_map(params) ->
        turn = if is_map(params["turn"]), do: params["turn"]["id"], else: params["turnId"]
        Map.merge(metadata, %{thread_id: params["threadId"], turn_id: turn})

      _ ->
        metadata
    end
  end

  defp error_class({label, _detail}) when is_atom(label), do: label
  defp error_class(label) when is_atom(label), do: label
  defp error_class(_), do: :app_server_error

  defp maybe_set_usage(metadata, payload) when is_map(payload) do
    usage = Map.get(payload, "usage") || Map.get(payload, :usage)

    if is_map(usage) do
      Map.put(metadata, :usage, usage)
    else
      metadata
    end
  end

  defp maybe_set_usage(metadata, _payload), do: metadata

  defp shell_escape(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end

  defp default_on_message(_message), do: :ok

  defp tool_call_name(params) when is_map(params) do
    case Map.get(params, "tool") || Map.get(params, :tool) || Map.get(params, "name") || Map.get(params, :name) do
      name when is_binary(name) ->
        case String.trim(name) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp tool_call_name(_params), do: nil

  defp tool_call_arguments(params) when is_map(params) do
    Map.get(params, "arguments") || Map.get(params, :arguments) || %{}
  end

  defp tool_call_arguments(_params), do: %{}

  defp send_message(port, message) do
    line = Jason.encode!(message) <> "\n"
    Port.command(port, line)
  end

  defp needs_input?("mcpServer/elicitation/request", payload) when is_map(payload), do: true

  defp needs_input?(method, payload)
       when is_binary(method) and is_map(payload) do
    String.starts_with?(method, "turn/") && input_required_method?(method, payload)
  end

  defp needs_input?(_method, _payload), do: false

  defp input_required_method?(method, payload) when is_binary(method) do
    method in [
      "turn/input_required",
      "turn/needs_input",
      "turn/need_input",
      "turn/request_input",
      "turn/request_response",
      "turn/provide_input",
      "turn/approval_required"
    ] || request_payload_requires_input?(payload)
  end

  defp request_payload_requires_input?(payload) do
    params = Map.get(payload, "params")
    needs_input_field?(payload) || needs_input_field?(params)
  end

  defp needs_input_field?(payload) when is_map(payload) do
    Map.get(payload, "requiresInput") == true or
      Map.get(payload, "needsInput") == true or
      Map.get(payload, "input_required") == true or
      Map.get(payload, "inputRequired") == true or
      Map.get(payload, "type") == "input_required" or
      Map.get(payload, "type") == "needs_input"
  end

  defp needs_input_field?(_payload), do: false
end
