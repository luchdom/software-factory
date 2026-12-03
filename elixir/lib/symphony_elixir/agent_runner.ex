# Modified for Software Factory.

defmodule SymphonyElixir.AgentRunner do
  @moduledoc """
  Executes a single tracker work item in its workspace with Codex.
  """

  require Logger
  alias SymphonyElixir.Codex.AppServer
  alias SymphonyElixir.{Config, OperatorScope, OperatorState, Orchestrator}
  alias SymphonyElixir.{PromptBuilder, RunHistory, Tracker, WorkflowStore, Workspace}
  alias SymphonyElixir.Tracker.Issue

  @type worker_host :: String.t() | nil

  @doc false
  @spec continue_with_issue_for_test(Issue.t(), ([String.t()] -> term())) ::
          {:continue, Issue.t()} | {:done, Issue.t()} | {:error, term()}
  def continue_with_issue_for_test(%Issue{} = issue, issue_state_fetcher)
      when is_function(issue_state_fetcher, 1) do
    continue_with_issue?(issue, issue_state_fetcher, Config.settings!().tracker)
  end

  @spec run(map(), pid() | nil, keyword()) :: :ok | no_return()
  def run(issue, codex_update_recipient \\ nil, opts \\ []) do
    # The orchestrator owns host retries so one worker lifetime never hops machines.
    runtime = workspace_options(opts[:runtime_attempt])
    opts = Keyword.put(opts, :workspace_options, runtime)
    worker_host = selected_worker_host(opts[:worker_host], runtime[:settings].worker.ssh_hosts)
    history_server = Keyword.get(opts, :history_server, RunHistory)

    history_opts =
      case opts[:runtime_attempt] do
        %{id: id, scope_id: scope} -> [attempt_id: id, scope_id: if(is_binary(scope), do: scope)]
        nil -> []
      end

    history_id =
      case RunHistory.start_run(issue, history_opts, history_server) do
        {:ok, id} -> id
        {:error, _} -> nil
      end

    opts = Keyword.put(opts, :history_id, history_id)

    Logger.info("Starting agent run for #{issue_context(issue)} worker_host=#{worker_host_for_log(worker_host)}")

    try do
      with :ok <- current_attempt_scope(opts), do: run_on_worker_host(issue, codex_update_recipient, opts, worker_host)
    rescue
      exception ->
        finish_attempt(codex_update_recipient, issue, opts, :failed)
        reraise exception, __STACKTRACE__
    else
      :ok ->
        finish_attempt(codex_update_recipient, issue, opts, :completed)
        :ok

      {:error, reason} ->
        outcome = if interrupted?(reason), do: :interrupted, else: :failed
        finish_attempt(codex_update_recipient, issue, opts, outcome)
        safe_reason = run_error(reason, opts)
        Logger.error("Agent run failed for #{issue_context(issue)}: #{inspect(safe_reason)}")
        raise RuntimeError, "Agent run failed for #{issue_context(issue)}: #{inspect(safe_reason)}"
    end
  end

  defp finish_attempt(recipient, issue, opts, outcome) do
    finished_at = DateTime.utc_now()

    outcome =
      with %{id: id} <- opts[:runtime_attempt],
           {:ok, observed} <- Orchestrator.observe(recipient, issue.id, id, {:finished, outcome, finished_at}) do
        observed
      else
        _ -> outcome
      end

    RunHistory.finish(opts[:history_id], outcome, Keyword.get(opts, :history_server, RunHistory))
  end

  defp workspace_options(%{settings: settings, workspace_root: root}), do: [settings: settings, workspace_root: root]

  defp workspace_options(nil) do
    {:ok, runtime} = WorkflowStore.workspace_settings()
    [settings: runtime.settings, workspace_root: runtime.workspace_root]
  end

  defp run_on_worker_host(issue, codex_update_recipient, opts, worker_host) do
    Logger.info("Starting worker attempt for #{issue_context(issue)} worker_host=#{worker_host_for_log(worker_host)}")

    runtime = opts[:workspace_options]

    case run_workspace(issue, worker_host, opts[:runtime_attempt], runtime) do
      {:ok, workspace} ->
        send_worker_runtime_info(codex_update_recipient, issue, worker_host, workspace, opts[:runtime_attempt])

        try do
          with :ok <- current_attempt_scope(opts),
               :ok <- Workspace.run_before_run_hook(workspace, issue, worker_host, runtime),
               :ok <- current_attempt_scope(opts) do
            run_codex_turns(workspace, issue, codex_update_recipient, opts, worker_host)
          end
        after
          Workspace.run_after_run_hook(workspace, issue, worker_host, runtime)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp run_workspace(_issue, nil, %{binding: %{"workspace" => workspace}}, _runtime) when is_binary(workspace), do: {:ok, workspace}
  defp run_workspace(issue, worker_host, _attempt, runtime), do: Workspace.create_for_issue(issue, worker_host, runtime)

  defp codex_message_handler(recipient, issue, opts, session) do
    case opts[:runtime_attempt] do
      %{id: id} ->
        fn message ->
          send(recipient, {:codex_worker_update, issue.id, id, self(), Map.put(message, :port_generation, session.port_generation)})
        end

      nil ->
        fn message ->
          RunHistory.record(opts[:history_id], message, Keyword.get(opts, :history_server, RunHistory))
          send_codex_update(recipient, issue, message)
        end
    end
  end

  defp send_codex_update(recipient, %Issue{id: issue_id}, message) when is_binary(issue_id) and is_pid(recipient) do
    send(recipient, {:codex_worker_update, issue_id, message})
    :ok
  end

  defp send_codex_update(_recipient, _issue, _message), do: :ok

  defp send_worker_runtime_info(recipient, %Issue{id: issue_id}, worker_host, workspace, attempt)
       when is_binary(issue_id) and is_pid(recipient) and is_binary(workspace) do
    info = %{worker_host: worker_host, workspace_path: workspace}

    case attempt do
      %{id: id} -> send(recipient, {:worker_runtime_info, issue_id, id, self(), info})
      nil -> send(recipient, {:worker_runtime_info, issue_id, info})
    end

    :ok
  end

  defp send_worker_runtime_info(_recipient, _issue, _worker_host, _workspace, _attempt), do: :ok

  defp run_codex_turns(workspace, issue, codex_update_recipient, opts, worker_host) do
    runtime = opts[:workspace_options]
    settings = runtime[:settings]
    max_turns = Keyword.get(opts, :max_turns, settings.agent.max_turns)
    fetcher = Keyword.get(opts, :issue_state_fetcher, &Tracker.fetch_issues_by_ids(&1, settings.tracker))

    start_opts = [worker_host: worker_host, issue: issue] ++ runtime ++ runtime_opts(codex_update_recipient, issue.id, opts)

    with {:ok, session} <- AppServer.start_session(workspace, start_opts) do
      opts = Keyword.put(opts, :project_context, session.project_context || %{})
      opts = Keyword.put(opts, :workflow_reporting, prompt_reporting(session, opts))
      opts = if opts[:runtime_attempt], do: Keyword.put(opts, :workflow, opts[:runtime_attempt].workflow), else: opts

      try do
        do_run_codex_turns(session, workspace, issue, codex_update_recipient, opts, fetcher, 1, max_turns)
      after
        AppServer.stop_session(session)
      end
    end
  end

  defp runtime_opts(recipient, issue_id, opts) when is_pid(recipient) do
    case opts[:runtime_attempt] do
      %{id: id, binding: binding, definition: definition, settings: settings} ->
        [
          runtime: &observe_runtime(recipient, issue_id, id, &1),
          report_definition: if(is_binary(binding["project_id"]), do: definition),
          require_report: opts[:owner_successor?],
          tracker_binding: Tracker.bind_agent_tools(settings)
        ]

      nil ->
        []
    end
  end

  defp runtime_opts(_recipient, _issue_id, _opts), do: []

  defp observe_runtime(recipient, issue_id, id, event)
       when elem(event, 0) in [:report, :notification, :thread_read],
       do: {:pending, Orchestrator.begin_observation(recipient, issue_id, id, event)}

  defp observe_runtime(recipient, issue_id, id, event), do: Orchestrator.observe(recipient, issue_id, id, event)

  defp prompt_reporting(%{reporting?: true, reply_handle: handle}, opts) do
    stage_data = Enum.map(opts[:runtime_attempt].definition.stages, &%{"id" => &1.id, "label" => &1.label})
    %{"available" => true, "stages" => stage_data, "first_stage" => hd(stage_data)["id"], "reply_handle" => handle}
  end

  defp prompt_reporting(_session, _opts), do: %{"available" => false, "stages" => [], "first_stage" => nil, "reply_handle" => nil}

  defp interrupted?({reason, _detail}), do: reason in [:turn_cancelled, :turn_input_required, :approval_required]
  defp interrupted?(_reason), do: false

  defp run_error(reason, opts) do
    if opts[:runtime_attempt] do
      case reason do
        {label, _detail} when is_atom(label) -> label
        label when is_atom(label) -> label
        _ -> :agent_run_failed
      end
    else
      reason
    end
  end

  defp do_run_codex_turns(app_session, workspace, issue, codex_update_recipient, opts, issue_state_fetcher, turn_number, max_turns) do
    with :ok <- current_attempt_scope(opts),
         prompt = build_turn_prompt(issue, opts, turn_number, max_turns) <> operator_instruction(issue.id, opts),
         :ok <- current_attempt_scope(opts),
         {:ok, turn_session} <-
           AppServer.run_turn(
             app_session,
             prompt,
             issue,
             on_message: codex_message_handler(codex_update_recipient, issue, opts, app_session)
           ) do
      Logger.info("Completed agent run for #{issue_context(issue)} session_id=#{turn_session[:session_id]} workspace=#{workspace} turn=#{turn_number}/#{max_turns}")

      tracker = opts[:workspace_options][:settings].tracker

      case next_turn(app_session, issue, issue_state_fetcher, tracker) do
        {:continue, refreshed_issue} when turn_number < max_turns ->
          Logger.info("Continuing agent run for #{issue_context(refreshed_issue)} after normal turn completion turn=#{turn_number}/#{max_turns}")

          do_run_codex_turns(
            app_session,
            workspace,
            refreshed_issue,
            codex_update_recipient,
            opts,
            issue_state_fetcher,
            turn_number + 1,
            max_turns
          )

        {:continue, refreshed_issue} ->
          Logger.info("Reached agent.max_turns for #{issue_context(refreshed_issue)} with issue still active; returning control to orchestrator")

          :ok

        {:done, _refreshed_issue} ->
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp next_turn(%{project_context: nil}, issue, fetcher, tracker), do: continue_with_issue?(issue, fetcher, tracker)
  defp next_turn(_project_session, issue, _fetcher, _tracker), do: {:done, issue}

  defp build_turn_prompt(issue, opts, 1, _max_turns), do: PromptBuilder.build_prompt(issue, opts)

  defp build_turn_prompt(_issue, _opts, turn_number, max_turns) do
    """
    Continuation guidance:

    - The previous Codex turn completed normally, but the tracker work item is still in an active state.
    - This is continuation turn ##{turn_number} of #{max_turns} for the current agent run.
    - Resume from the current workspace and workpad state instead of restarting from scratch.
    - The original task instructions and prior turn context are already present in this thread, so do not restate them before acting.
    - Focus on the remaining ticket work and do not end the turn while the issue stays active unless you are truly blocked.
    """
  end

  defp current_attempt_scope(opts) do
    case opts[:runtime_attempt] do
      %{scope_id: scope_id} ->
        with {:ok, snapshot} <- WorkflowStore.snapshot(),
             true <- OperatorScope.observation_id(snapshot) == scope_id do
          :ok
        else
          _ -> {:error, :runtime_scope_changed}
        end

      nil ->
        :ok
    end
  end

  defp operator_instruction(issue_id, opts) do
    {scope_id, path} =
      case opts[:runtime_attempt] do
        %{settings: settings, scope_id: scope_id, operator_state_path: path} ->
          {instruction_scope(settings, scope_id), path}

        nil ->
          {instruction_scope(Config.settings!(), OperatorScope.observation_id()), OperatorState.path()}
      end

    with {:ok, state} <- OperatorState.load(path),
         text when is_binary(text) and text != "" <- OperatorState.instructions(state, scope_id)[issue_id] do
      "\n\n## Saved operator instruction\n\nApply this instruction within the existing issue scope and required gates:\n\n" <> text
    else
      _ -> ""
    end
  end

  defp instruction_scope(%{project: %{}}, _scope), do: :legacy
  defp instruction_scope(_settings, :memory), do: :legacy
  defp instruction_scope(_settings, scope), do: scope

  defp continue_with_issue?(%Issue{id: issue_id} = issue, issue_state_fetcher, tracker) when is_binary(issue_id) do
    case issue_state_fetcher.([issue_id]) do
      {:ok, [%Issue{} = refreshed_issue | _]} ->
        if active_issue_state?(refreshed_issue.state, tracker.active_states) and Issue.routable?(refreshed_issue, tracker.required_labels) do
          {:continue, refreshed_issue}
        else
          {:done, refreshed_issue}
        end

      {:ok, []} ->
        {:done, issue}

      {:error, reason} ->
        {:error, {:issue_state_refresh_failed, reason}}
    end
  end

  defp continue_with_issue?(issue, _issue_state_fetcher, _tracker), do: {:done, issue}

  defp active_issue_state?(state_name, active_states) when is_binary(state_name) do
    normalized_state = normalize_issue_state(state_name)
    Enum.any?(active_states, &(normalize_issue_state(&1) == normalized_state))
  end

  defp active_issue_state?(_state_name, _active_states), do: false

  defp selected_worker_host(nil, []), do: nil

  defp selected_worker_host(preferred_host, configured_hosts) when is_list(configured_hosts) do
    hosts =
      configured_hosts
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    case preferred_host do
      host when is_binary(host) and host != "" -> host
      _ when hosts == [] -> nil
      _ -> List.first(hosts)
    end
  end

  defp worker_host_for_log(nil), do: "local"
  defp worker_host_for_log(worker_host), do: worker_host

  defp normalize_issue_state(state_name) when is_binary(state_name) do
    state_name
    |> String.trim()
    |> String.downcase()
  end

  defp issue_context(%Issue{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end
end
