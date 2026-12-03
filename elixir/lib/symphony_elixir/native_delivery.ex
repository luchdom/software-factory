defmodule SymphonyElixir.NativeDelivery do
  @moduledoc "Durable, host-owned publication of one verified issue, followed by a private completion notice."

  alias SymphonyElixir.Linear.Client
  alias SymphonyElixir.{OperatorScope, OperatorTelegram, ProjectVerification}

  @retryable_telegram [:unpaired, :scope_unavailable, :telegram_unavailable, :telegram_rejected, :externally_managed]
  @next_phase %{"prepared" => "publish", "merged" => "done", "done" => "notice", "sent" => "sent", "unknown" => "unknown", "unsent" => "notice", "blocked" => "blocked"}
  @progress %{
    "prepared" => "Publishing the reviewed revision.",
    "merged" => "Merge verified. Confirming Done in Linear.",
    "done" => "Merge and Linear Done confirmed. Telegram notification queued.",
    "sent" => "Telegram completion message delivered."
  }

  @issue """
  query SymphonyDeliveryIssue($id: String!) {
    issue(id: $id) { id identifier url archivedAt project { slugId } state { id name type }
      team { states { nodes { id name type } } } }
  }
  """
  @done """
  mutation SymphonyDeliveryDone($id: String!, $state: String!) {
    issueUpdate(id: $id, input: {stateId: $state}) { success }
  }
  """

  @spec enabled?(map() | nil) :: boolean()
  def enabled?(%{"coordinator_enabled" => true, "intake_owner" => "symphony", "delivery_policy" => %{"completion" => "merge"}}), do: true
  def enabled?(_), do: false

  @spec handoff(map(), map()) :: {:ok, map()} | {:error, atom()}
  def handoff(entry, project) do
    with %{
           current_occurrence_id: nil,
           root_id: root,
           occurrences: [
             %{stage_id: "handoff", outcome: "completed"},
             %{stage_id: "evaluate", outcome: "completed", id: pm},
             %{stage_id: "review", outcome: "completed", id: staff},
             %{stage_id: "qa", outcome: "completed", id: qa} | _
           ],
           waits: waits
         }
         when is_binary(root) <- entry[:workflow],
         false <- Enum.any?(waits, &(&1.status == "open")),
         %{"occurrence_id" => ^qa, "status" => "passed", "source_sha256" => source} = receipt <- entry[:landing_receipt] do
      {:ok,
       %{
         "phase" => "prepare",
         "scope" => entry.scope_id,
         "digest" => project["workflow_digest"],
         "binding" => Map.take(entry.binding, ~w(project_id issue_id identifier workspace workflow_id attempt_id)),
         "identifier" => entry.identifier,
         "title" => entry.issue.title |> String.split() |> Enum.join(" ") |> String.slice(0, 180),
         "thread" => root,
         "source" => source,
         "receipt" => receipt,
         "gates" => %{"qa" => qa, "staff-engineer" => staff, "product-manager" => pm}
       }}
    else
      _ -> {:error, :native_handoff_requires_completed_qa_review_and_acceptance}
    end
  end

  @spec pending(map(), map(), String.t()) :: {String.t(), map()} | nil
  def pending(holds, project, scope) do
    holds
    |> Enum.filter(fn {_, hold} ->
      job = hold["delivery"]
      job && job["phase"] in ~w(prepare publish done notice sending) && job["scope"] == scope && matches_workflow?(project, job["digest"])
    end)
    |> Enum.min_by(
      fn {id, hold} ->
        {hold["delivery"]["phase"] in ~w(notice sending), hold["delivery"]["checked_at"] || "", id}
      end,
      fn -> nil end
    )
  end

  @spec advance(map(), map(), keyword()) :: map()
  def advance(job, admission, opts \\ []) do
    project = admission.settings.project
    query = Keyword.get(opts, :query, &Client.graphql(&1, &2, tracker_settings: admission.settings.tracker))
    helper = Keyword.get(opts, :helper, &helper/3)
    current = Keyword.get(opts, :current, &ProjectVerification.current?/4)
    notify = Keyword.get(opts, :notify, &OperatorTelegram.delivery_finished/2)
    active = Keyword.get(opts, :scope, &OperatorScope.observation_id/0)

    same_scope = job["scope"] == active.() and job["scope"] == admission.scope_id

    if enabled?(project) and same_scope and matches_workflow?(project, job["digest"]) do
      step(job["phase"], job, project, query, helper, current, notify)
    else
      %{"status" => "waiting", "detail" => "The original project and delivery policy must be active."}
    end
  end

  defp matches_workflow?(project, digest),
    do: digest == project["workflow_digest"] or digest in Map.get(project, "compatible_workflow_digests", [])

  defp step("prepare", job, project, _query, helper, current, _notify) do
    issue = %{id: job["binding"]["issue_id"], identifier: job["identifier"]}

    if current.(project, issue, job["binding"], job["receipt"]),
      do: helper.("prepare", project, job),
      else: %{"status" => "blocked", "detail" => "The QA receipt no longer matches the worktree. Repeat QA and the independent reviews."}
  end

  defp step(phase, job, project, query, helper, _current, _notify) when phase in ["publish", "done"] do
    case tracker_state(query, project, job) do
      {:ok, status, _state, _url} when phase == "publish" ->
        helper.(if(status == :done, do: "observe", else: "publish"), project, job)

      {:ok, :done, _, url} ->
        %{"status" => "done", "issue_url" => url}

      {:ok, :active, state, _} ->
        # Even a successful write needs a separate provider read before notification.
        query.(@done, %{"id" => job["binding"]["issue_id"], "state" => state})

        case tracker_state(query, project, job) do
          {:ok, :done, _, url} -> %{"status" => "done", "issue_url" => url}
          _ -> %{"status" => "waiting", "detail" => "Waiting for Linear to confirm Done."}
        end

      error ->
        error
    end
  end

  defp step("sending", job, project, _query, _helper, _current, notify) do
    text =
      Enum.join(
        ["#{project["name"]} · #{job["identifier"]} completed", job["title"], "Merged into #{project["base_branch"]} at #{String.slice(job["merge"], 0, 12)}", job["pr"], job["issue_url"]],
        "\n"
      )

    case notify.(job["scope"], text) do
      {:ok, id} ->
        %{"status" => "sent", "message_id" => id}

      {:error, reason} when reason in @retryable_telegram ->
        %{"status" => "unsent", "detail" => "Waiting for the project's paired Telegram chat to accept the completion message."}

      _ ->
        %{"status" => "unknown", "detail" => "Telegram delivery is unconfirmed. Check the paired chat."}
    end
  end

  defp tracker_state(query, project, job) do
    id = job["binding"]["issue_id"]

    with {:ok,
          %{
            "data" => %{
              "issue" => %{
                "id" => ^id,
                "identifier" => identifier,
                "archivedAt" => nil,
                "project" => %{"slugId" => slug},
                "state" => current,
                "team" => %{"states" => %{"nodes" => states}},
                "url" => url
              }
            }
          }} <- query.(@issue, %{"id" => id}),
         true <- slug == project["linear_project"] and identifier == job["identifier"],
         policy = project["delivery_policy"]["states"],
         [%{"id" => target}] <- Enum.filter(states, &(&1["name"] == policy["done"] and &1["type"] == "completed")),
         true <- current["id"] == target or current["name"] in Enum.map(~w(todo active review), &policy[&1]) do
      {:ok, if(current["id"] == target, do: :done, else: :active), target, url}
    else
      {:error, _} -> %{"status" => "waiting", "detail" => "Linear is unavailable. The coordinator will check again."}
      _ -> %{"status" => "waiting", "detail" => "Linear has not confirmed the assigned issue, project and expected workflow state."}
    end
  end

  defp helper(action, project, job) do
    script = Path.join(Path.dirname(project["helper"]), "symphony_publish.py")

    profile =
      project
      |> Map.take(~w(id repository_key repository origin state_root base_branch linear_project delivery_policy intake_owner coordinator_enabled))
      |> Map.put("workflow_digest", job["digest"])

    with {bytes, 0} <- System.cmd("python3", ["-E", "-s", "-B", script, action, Jason.encode!(profile), Jason.encode!(job)], stderr_to_stdout: true),
         {:ok, %{"status" => _} = result} <- Jason.decode(bytes) do
      result
    else
      _ -> %{"status" => "waiting", "detail" => "The host publisher is unavailable."}
    end
  end

  @spec record(map(), map()) :: map()
  def record(hold, result) do
    job = Map.put(hold["delivery"], "checked_at", DateTime.to_iso8601(DateTime.utc_now()))

    phase = Map.get(@next_phase, result["status"], job["phase"])
    detail = Map.get(@progress, result["status"], result["detail"])

    job = job |> Map.merge(Map.take(result, ~w(head base tree merge pr issue_url message_id))) |> Map.put("phase", phase)
    job = if phase == "publish", do: Map.drop(job, ~w(receipt gates thread)), else: job
    finished = phase in ~w(notice sending sent unknown)
    job = if finished, do: Map.take(job, ~w(phase scope digest identifier title merge pr issue_url message_id checked_at)), else: job

    reason =
      cond do
        finished -> "delivered"
        phase == "blocked" -> "awaiting_review"
        true -> "native_delivery"
      end

    Map.merge(hold, %{"delivery" => job, "reason" => reason, "detail" => detail})
  end
end
