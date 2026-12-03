defmodule SymphonyElixir.ProjectVerification do
  @moduledoc """
  Records profile-authorized host verification for an exact workflow occurrence.
  """

  alias SymphonyElixir.{OperatorScope, OperatorState, PathSafety}
  alias SymphonyElixir.{Project, VerificationCommand, Workflow}

  @max_receipts 32
  @max_bytes 128_000
  @terminal ~w(passed failed blocked interrupted)
  @diagnostics [
    {"failed", "lockfile_inconsistent", ~r/package\.json and (?:package-lock\.json|npm-shrinkwrap\.json)[^\n]{0,80} are in sync|Missing:[^\n]+ from lock file|\bNU1004\b/i,
     "The dependency lockfile is inconsistent with the worktree's dependency declarations.", "Update and check in the dependency lockfile, then run QA again."},
    {"blocked", "dotnet_sdk_unavailable", ~r/A compatible .NET SDK was not found|No .NET SDKs were found|NETSDK1045|Requested SDK version:/i,
     "The host could not load the .NET SDK pinned by the worktree.", "Install the SDK version in global.json into the approved profile host tools, then confirm another attempt."},
    {"blocked", "chromium_unavailable", ~r/Executable doesn't exist at|Looks like Playwright was just installed|download new browsers/i, "Playwright could not find the browser executable.",
     "Run the configured Playwright browser installation step on the host, then confirm another attempt."},
    {"blocked", "chromium_launch_failed", ~r/MachPortRendezvousServer|no usable sandbox|Failed to launch (?:the )?browser process/i, "Chromium could not launch on the host.",
     "Check Chromium startup and local permissions in the verification environment, then confirm another attempt."},
    {"blocked", "loopback_unavailable", ~r/(?:ECONNREFUSED|ERR_CONNECTION_REFUSED)[^\n]*(?:localhost|127\.0\.0\.1|\[::1\])|listen EADDRINUSE|Timed out waiting .*config\.webServer/i,
     "The verification web server was unavailable on loopback.", "Check the verification ports and confirm the local backend can start before retrying."},
    {"blocked", "registry_unavailable", ~r/npm[^\n]*(?:ERR!|error)[^\n]*(?:EAI_AGAIN|ENOTFOUND|ECONNRESET|ETIMEDOUT|ECONNREFUSED|ENETUNREACH)|NU1301/i,
     "The package registry could not be reached from the host.", "Check host DNS and registry access, then rerun the workspace bootstrap step before retrying."}
  ]
  @test_failure ~r/AssertionError|Assert\.[a-z]+\(\) Failure|expect\(received\)|Test Run Failed|Failed:\s*[1-9][0-9]*|[1-9][0-9]* failed/i
  @source_diagnostic ~r/(?:^|[ \t:])error[ \t]+((?:CA|CS|IDE|TS)[0-9]{4})[ \t]*:/m
  @retryable ~w(executable_unavailable preparation_failed verification_busy) ++
               for({"blocked", id, _pattern, _reason, _action} <- @diagnostics, do: id)

  @spec configured?(map() | nil, String.t()) :: boolean()
  def configured?(project, stage) do
    match?({:ok, %{"stage" => ^stage}}, policy(project))
  end

  @spec retryable?(term()) :: boolean()
  def retryable?(%{"status" => "blocked", "code" => code}), do: code in @retryable
  def retryable?(_receipt), do: false

  @spec run(map(), map(), map(), String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  def run(project, issue, binding, occurrence_id, attempt_id, opts \\ []) do
    with {:ok, context} <- context(project, issue, binding, occurrence_id, attempt_id),
         {:ok, key} <- receipt_key(opts) do
      VerificationCommand.with_lock(context.path, fn -> verify(context, key, opts) end)
    end
  end

  @spec current?(map(), map(), map(), map()) :: boolean()
  def current?(project, issue, binding, %{"status" => "passed", "occurrence_id" => occurrence, "attempt_id" => attempt} = receipt) do
    with {:ok, context} <- context(project, issue, binding, occurrence, attempt),
         {:ok, journal} <- read_journal(context),
         ^receipt <- current_receipt(journal),
         {:ok, source} <- VerificationCommand.fingerprint(context.project, context.workspace),
         :ok <- verify_binding(context) do
      source == receipt["source_sha256"]
    else
      _ -> false
    end
  end

  def current?(_project, _issue, _binding, _receipt), do: false

  defp policy(%{"automatic_verification" => %{"stage" => stage, "steps" => steps} = policy})
       when map_size(policy) == 2 and is_binary(stage) and is_list(steps) and length(steps) in 1..8 do
    if Enum.all?(steps, &valid_step?/1) and Enum.any?(steps, &(&1["kind"] == "check")),
      do: {:ok, policy},
      else: {:error, :verification_unconfigured}
  end

  defp policy(_project), do: {:error, :verification_unconfigured}

  defp valid_step?(%{"label" => label, "kind" => kind, "argv" => argv} = step)
       when map_size(step) == 3 and kind in ["prepare", "check"] and is_list(argv) and length(argv) in 1..16 do
    valid_text?(label, 80) and Enum.all?(argv, &valid_text?(&1, 256))
  end

  defp valid_step?(_step), do: false

  defp valid_text?(value, max) when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= max do
    String.valid?(value) and String.trim(value) == value and not Regex.match?(~r/[\x00-\x1f]/, value)
  end

  defp valid_text?(_value, _max), do: false

  defp context(project, issue, binding, occurrence, attempt) do
    with {:ok, policy} <- policy(project),
         true <- frozen_stage?(policy["stage"]),
         true <- Project.current() == project,
         {:ok, %{kind: :profile, profile_id: profile, root: root} = scope} <- OperatorScope.current(),
         true <- profile == project["id"] and root == project["state_root"],
         true <- OperatorScope.public_id?(occurrence) and OperatorScope.public_id?(attempt),
         {:ok, registration} <- Project.inspect_issue(issue, project),
         true <- exact_binding?(binding, registration, project, attempt) do
      build_context(scope, project, issue, policy, binding, registration, occurrence, attempt)
    else
      {:error, :verification_unconfigured} = error -> error
      _ -> {:error, :verification_binding_invalid}
    end
  end

  defp frozen_stage?(stage) do
    case Workflow.current() do
      {:ok, %{config: %{"workflow_reporting" => %{"stages" => stages}}}} when is_list(stages) ->
        Enum.any?(stages, &match?(%{"id" => ^stage}, &1))

      _ ->
        false
    end
  end

  defp exact_binding?(binding, registration, project, attempt) when is_map(binding) do
    keys = ~w(issue_id identifier workspace workflow_id)

    Enum.all?(keys, &is_binary(registration[&1])) and
      Map.take(binding, keys) == Map.take(registration, keys) and
      binding["project_id"] == project["id"] and binding["attempt_id"] == attempt
  end

  defp exact_binding?(_binding, _registration, _project, _attempt), do: false

  defp build_context(scope, project, issue, policy, binding, registration, occurrence, attempt) do
    identity =
      Map.take(binding, ~w(project_id issue_id identifier workspace workflow_id attempt_id))
      |> Map.merge(%{
        "scope" => scope.id,
        "occurrence_id" => occurrence,
        "policy_sha256" => OperatorScope.digest(policy)
      })

    filename = OperatorScope.digest({attempt, occurrence}) <> ".json"
    path = Path.join([scope.root, ".symphony", "automatic-verification", filename])

    {:ok,
     %{
       identity: identity,
       path: path,
       scope: scope,
       project: project,
       issue: issue,
       registration: registration,
       workspace: registration["workspace"],
       steps: policy["steps"]
     }}
  end

  defp receipt_key(opts) do
    case Keyword.get(opts, :retry_id) do
      nil -> {:ok, "initial"}
      id -> if OperatorScope.public_id?(id), do: {:ok, "retry:" <> id}, else: {:error, :verification_retry_not_allowed}
    end
  end

  defp verify(context, key, opts) do
    with {:ok, journal} <- read_journal(context) do
      resume(journal["receipts"][key], context, journal, key, opts)
    end
  end

  defp resume(%{"status" => "pending"} = receipt, context, journal, key, _opts) do
    save_result(context, journal, key, interrupted(receipt, "execution_unconfirmed"))
  end

  defp resume(%{} = completed, _context, _journal, _key, _opts), do: {:ok, completed}

  defp resume(nil, context, journal, key, opts) do
    if permitted?(journal, key) do
      perform(context, journal, key, opts)
    else
      {:error, :verification_retry_not_allowed}
    end
  end

  defp permitted?(journal, "initial"), do: is_nil(journal["latest"])

  defp permitted?(journal, "retry:" <> _id) do
    map_size(journal["receipts"]) < @max_receipts and retryable?(current_receipt(journal))
  end

  defp perform(context, journal, key, opts) do
    with :ok <- verify_binding(context),
         {:ok, source} <- VerificationCommand.fingerprint(context.project, context.workspace),
         receipt = pending_receipt(context, source, key),
         {:ok, _receipt} <- save_result(context, journal, key, receipt) do
      argv_lists = Enum.map(context.steps, & &1["argv"])

      command_opts = Keyword.take(opts, [:timeout_ms]) ++ [include_output: true, source_sha256: source]

      raw_result =
        VerificationCommand.with_lock(context.scope.root, fn ->
          VerificationCommand.run(context.project, context.workspace, argv_lists, command_opts)
        end)

      result = result_receipt(raw_result, context, receipt)
      save_result(context, journal, key, result)
    end
  end

  defp pending_receipt(context, source, key) do
    context.identity
    |> Map.take(~w(attempt_id occurrence_id policy_sha256))
    |> Map.merge(%{
      "receipt_id" => OperatorScope.digest({context.identity, key}),
      "source_sha256" => source,
      "status" => "pending",
      "started_at" => now()
    })
  end

  defp result_receipt(result, context, receipt) do
    with {:ok, source} <- VerificationCommand.fingerprint(context.project, context.workspace),
         :ok <- verify_binding(context) do
      if source == receipt["source_sha256"] do
        record_outcome(result, context.steps, receipt)
      else
        complete(receipt, "blocked", "source_changed", nil, "The checkout changed during host verification.", "Review the changes and start a new QA occurrence against the intended source.")
      end
    else
      {:error, reason} -> interrupted(receipt, Atom.to_string(reason))
    end
  end

  defp verify_binding(context) do
    with {:ok, scope} <- OperatorScope.current(),
         true <- scope == context.scope and Project.current() == context.project,
         {:ok, registration} <- Project.inspect_issue(context.issue, context.project),
         true <- registration == context.registration do
      :ok
    else
      _ -> {:error, :verification_binding_invalid}
    end
  end

  defp record_outcome(%{"status" => "completed", "code" => 0, "source_sha256" => source}, _steps, %{"source_sha256" => source} = receipt) do
    complete(receipt, "passed", "verified", nil, "Host verification passed.", nil)
  end

  defp record_outcome(%{"status" => "completed", "code" => code, "step" => index, "output" => output}, steps, receipt)
       when is_integer(index) and code != 0 do
    step = Enum.at(steps, index)
    {status, identifier, reason, next_action} = diagnose(step, code, output)
    complete(receipt, status, identifier, step["label"], reason, next_action)
  end

  defp record_outcome(%{"status" => status}, _steps, receipt) when status in ["source_changed", "source_unavailable"] do
    complete(receipt, "blocked", status, nil, "The exact verification source could not be confirmed.", "Review the registered checkout and start a new QA occurrence against the intended source.")
  end

  defp record_outcome(%{"status" => "executable_unavailable", "step" => index}, steps, receipt) when is_integer(index) do
    %{"label" => label} = Enum.fetch!(steps, index)
    complete(receipt, "blocked", "executable_unavailable", label, "#{label} could not start.", prerequisite(label))
  end

  defp record_outcome({:error, :verification_busy}, steps, receipt), do: record_outcome(%{"status" => "busy"}, steps, receipt)

  defp record_outcome(%{"status" => "busy"}, _steps, receipt) do
    complete(receipt, "blocked", "verification_busy", nil, "A host check already owns this profile.", "Wait for the active host check to finish, then confirm another verification attempt.")
  end

  defp record_outcome(%{"status" => "timed_out", "step" => index}, steps, receipt) do
    step = if is_integer(index), do: Enum.at(steps, index)["label"]
    complete(receipt, "interrupted", "timed_out", step, "Host verification reached its time limit.", "Inspect the workspace and any local services before starting a new QA occurrence.")
  end

  defp record_outcome(_result, _steps, receipt), do: interrupted(receipt, "execution_unconfirmed")

  defp diagnose(step, code, output) do
    case Enum.find(@diagnostics, fn {_status, _id, pattern, _reason, _action} -> Regex.match?(pattern, output) end) do
      {status, id, _pattern, reason, action} -> {status, id, reason, action}
      nil -> diagnose_exit(step, code, output)
    end
  end

  defp diagnose_exit(%{"kind" => "prepare", "label" => label}, code, _output) do
    {"blocked", "preparation_failed", "#{label} exited with code #{code}.", "Check the output for “#{label}” on the host, then confirm another attempt."}
  end

  defp diagnose_exit(%{"kind" => "check", "label" => label}, code, output) do
    diagnostics = @source_diagnostic |> Regex.scan(output, capture: :all_but_first) |> List.flatten() |> Enum.uniq() |> Enum.take(4)

    cond do
      diagnostics != [] ->
        codes = Enum.join(diagnostics, ", ")
        {"failed", "source_diagnostics", "Verification reported build or formatting errors #{codes}.", "Fix the listed errors in the saved workspace, then run QA again."}

      Regex.match?(@test_failure, output) ->
        {"failed", "tests_failed", "The verification command reported failing tests.", "Inspect the test failures locally and fix the workspace before repeating QA."}

      true ->
        {"failed", "check_failed", "#{label} exited with code #{code}.", "Inspect the check failure locally and fix the workspace before repeating QA."}
    end
  end

  defp prerequisite(label) do
    "Complete the host prerequisite “#{label}” using the trusted project profile, then confirm another attempt."
  end

  defp interrupted(receipt, reason) do
    complete(receipt, "interrupted", reason, nil, "Host verification could not confirm a result.", "Inspect the workspace and any local services before starting a new QA occurrence.")
  end

  defp complete(receipt, status, code, step, reason, next_action) do
    Map.merge(receipt, %{
      "status" => status,
      "code" => code,
      "step" => step,
      "reason" => reason,
      "next_action" => next_action,
      "finished_at" => now()
    })
  end

  defp read_journal(%{path: path, identity: identity}) do
    with {:ok, ^path} <- PathSafety.canonicalize(path),
         {:ok, data} <- read_private(path),
         {:ok, %{"identity" => ^identity, "latest" => latest, "receipts" => receipts} = journal} <- Jason.decode(data),
         true <- valid_receipts?(latest, receipts, identity) do
      {:ok, journal}
    else
      {:error, :enoent} -> {:ok, %{"identity" => identity, "latest" => nil, "receipts" => %{}}}
      _ -> {:error, :verification_receipt_unavailable}
    end
  end

  defp read_private(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, mode: mode, size: size, links: 1}} when size <= @max_bytes ->
        if Bitwise.band(mode, 0o077) == 0, do: File.read(path), else: {:error, :unsafe_receipt}

      {:error, :enoent} ->
        {:error, :enoent}

      _ ->
        {:error, :unsafe_receipt}
    end
  end

  defp valid_receipts?(latest, receipts, identity)
       when is_binary(latest) and is_map(receipts) and map_size(receipts) <= @max_receipts do
    Map.has_key?(receipts, latest) and
      Enum.all?(receipts, fn {key, receipt} -> valid_receipt?(key, receipt, latest, identity) end)
  end

  defp valid_receipts?(_latest, _receipts, _identity), do: false

  defp valid_receipt?(key, %{"status" => status, "source_sha256" => source, "receipt_id" => id} = receipt, latest, identity)
       when status in ["pending" | @terminal] and is_binary(source) and byte_size(source) == 64 do
    fields = ~w(attempt_id occurrence_id policy_sha256)

    (status != "pending" or key == latest) and
      id == OperatorScope.digest({identity, key}) and
      Map.take(receipt, fields) == Map.take(identity, fields)
  end

  defp valid_receipt?(_key, _receipt, _latest, _identity), do: false

  defp current_receipt(journal), do: journal["receipts"][journal["latest"]]

  defp save_result(context, journal, key, receipt) do
    updated = %{journal | "latest" => key, "receipts" => Map.put(journal["receipts"], key, receipt)}

    with {:ok, path} when path == context.path <- PathSafety.canonicalize(context.path),
         :ok <- OperatorState.save(path, updated) do
      {:ok, receipt}
    else
      _ -> {:error, :verification_receipt_unavailable}
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
