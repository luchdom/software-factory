defmodule SymphonyElixir.NativeDeliveryTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{NativeDelivery, OperatorState}

  setup do
    root = Path.join(System.tmp_dir!(), "native-delivery-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    project = %{
      "intake_owner" => "symphony",
      "coordinator_enabled" => true,
      "workflow_digest" => "digest",
      "name" => "Inventory",
      "base_branch" => "main",
      "linear_project" => "inventory",
      "helper" => Path.join(root, "workspace.py"),
      "delivery_policy" => %{"completion" => "merge", "states" => %{"todo" => "Todo", "active" => "In Progress", "review" => "In Review", "done" => "Done"}}
    }

    binding = %{"issue_id" => "issue", "identifier" => "ENG-1", "workspace" => root, "attempt_id" => "attempt"}
    stages = for s <- ~w(handoff evaluate review qa), do: %{id: s <> "-id", stage_id: s, outcome: "completed"}

    entry = %{
      identifier: "ENG-1",
      issue: %{id: "issue", title: "Correct totals"},
      scope_id: "scope",
      binding: binding,
      workflow: %{current_occurrence_id: nil, root_id: "thread", waits: [], occurrences: stages},
      landing_receipt: %{"status" => "passed", "occurrence_id" => "qa-id", "source_sha256" => "source"}
    }

    {:ok, job} = NativeDelivery.handoff(entry, project)
    %{admission: %{settings: %{project: project, tracker: %{}}, scope_id: "scope"}, job: job, entry: entry, root: root}
  end

  defp advance(c, phase, opts), do: NativeDelivery.advance(%{c.job | "phase" => phase}, c.admission, [scope: fn -> "scope" end] ++ opts)

  defp row(state) do
    done = %{"id" => "d", "name" => "Done", "type" => "completed"}
    active = %{"id" => "a", "name" => state, "type" => "started"}

    item = %{
      "id" => "issue",
      "identifier" => "ENG-1",
      "archivedAt" => nil,
      "project" => %{"slugId" => "inventory"},
      "state" => if(state == "Done", do: done, else: active),
      "url" => "issue-url",
      "team" => %{"states" => %{"nodes" => [done]}}
    }

    {:ok, %{"data" => %{"issue" => item}}}
  end

  test "only an ordered, completed handoff for the passing QA occurrence qualifies", c do
    assert NativeDelivery.enabled?(c.admission.settings.project)
    refute NativeDelivery.enabled?(nil)

    for entry <- [
          put_in(c.entry.workflow.current_occurrence_id, "still-active"),
          put_in(c.entry.workflow.waits, [%{status: "open"}]),
          put_in(c.entry.landing_receipt["occurrence_id"], "earlier"),
          put_in(c.entry.workflow.occurrences, [])
        ] do
      assert {:error, _} = NativeDelivery.handoff(entry, c.admission.settings.project)
    end

    assert c.job["gates"] == %{"qa" => "qa-id", "staff-engineer" => "review-id", "product-manager" => "evaluate-id"}
    assert NativeDelivery.advance(c.job, c.admission, scope: fn -> "another" end)["status"] == "waiting"
    assert NativeDelivery.advance(c.job, c.admission)["status"] == "waiting"
  end

  test "prepare checks the exact receipt and handles failed host execution", c do
    assert advance(c, "prepare", current: fn _, _, _, _ -> false end)["status"] == "blocked"
    File.write!(Path.join(c.root, "symphony_publish.py"), "import json\nprint(json.dumps({'status':'prepared'}))")
    current = fn _, %{id: "issue"}, binding, receipt -> binding == c.job["binding"] and receipt == c.job["receipt"] end
    assert advance(c, "prepare", current: current) == %{"status" => "prepared"}
    File.write!(Path.join(c.root, "symphony_publish.py"), "raise SystemExit(1)")
    assert advance(c, "prepare", current: current)["status"] == "waiting"
    assert advance(c, "prepare", [])["status"] == "blocked"
  end

  test "publishing reads the correct tracker state and fails closed on unavailable or moved issues", c do
    helper = fn action, _, _ -> %{"action" => action} end

    for {state, action} <- [{"In Progress", "publish"}, {"Done", "observe"}] do
      assert advance(c, "publish", query: fn _, _ -> row(state) end, helper: helper) == %{"action" => action}
    end

    for reply <- [row("Canceled"), {:error, :offline}, {:ok, %{"errors" => []}}] do
      assert advance(c, "publish", query: fn _, _ -> reply end)["status"] == "waiting"
    end
  end

  test "a lost Linear write response is reconciled by reading Done even on a later poll", c do
    tracker = fn document, _ ->
      if String.contains?(document, "mutation") do
        Process.put(:state, "Done")
        {:error, :reply_lost}
      else
        row(Process.get(:state, "In Progress"))
      end
    end

    assert advance(c, "done", query: tracker) == %{"status" => "done", "issue_url" => "issue-url"}
    assert advance(c, "done", query: fn "query" <> _, _ -> row("Done") end)["status"] == "done"
    assert advance(c, "done", query: fn _, _ -> row("In Progress") end)["status"] == "waiting"
  end

  test "completed notifications share the bounded history while outstanding messages survive compaction" do
    sent =
      for n <- 1..90, into: %{} do
        id = "ENG-#{n}"
        {id, %{"delivery" => %{"phase" => "sent", "checked_at" => String.pad_leading(Integer.to_string(n), 3, "0")}}}
      end

    pending = %{"delivery" => %{"phase" => "notice"}}
    holds = Map.put(sent, "waiting", pending)
    saved = OperatorState.compact(%{OperatorState.default() | holds: holds}, %{issues: MapSet.new(), operations: MapSet.new()})
    assert saved.holds["waiting"] == pending and saved.holds["ENG-90"] == sent["ENG-90"]
    refute saved.holds["ENG-1"]
    assert map_size(saved.holds) == 65
  end

  test "the saved phases prioritize publication, release the slot at Done and distinguish unknown sends", c do
    hold = %{"identifier" => "ENG-1", "reason" => "native_delivery", "delivery" => c.job}
    step = &NativeDelivery.record(&1, Map.merge(%{"status" => &2, "detail" => "detail"}, &3))
    publishing = step.(hold, "prepared", %{"head" => "h", "base" => "b", "tree" => "t"})
    assert publishing["delivery"]["phase"] == "publish" and not Map.has_key?(publishing["delivery"], "gates")
    assert step.(publishing, "waiting", %{})["delivery"]["phase"] == "publish"
    assert step.(hold, "blocked", %{})["delivery"]["phase"] == "blocked"
    merged = step.(publishing, "merged", %{"pr" => "pr-url", "merge" => "abcdef0123456789"})
    notice = step.(merged, "done", %{"issue_url" => "issue-url"})
    assert notice["reason"] == "delivered"
    assert NativeDelivery.pending(%{"a" => notice, "b" => hold}, c.admission.settings.project, "scope") == {"b", hold}
    assert NativeDelivery.pending(%{"a" => notice}, c.admission.settings.project, "foreign") == nil
    assert NativeDelivery.pending(%{}, c.admission.settings.project, "scope") == nil
    sending = %{c | job: Map.put(notice["delivery"], "phase", "sending")}

    assert advance(sending, "sending",
             notify: fn "scope", msg ->
               assert msg =~ "Inventory · ENG-1 completed" and msg =~ "main at abcdef012345" and msg =~ "pr-url\nissue-url"
               {:ok, 45}
             end
           ) == %{"status" => "sent", "message_id" => 45}

    assert advance(sending, "sending", notify: fn _, _ -> {:error, :unpaired} end)["status"] == "unsent"
    assert advance(sending, "sending", notify: fn _, _ -> {:error, :timeout} end)["status"] == "unknown"
    assert step.(notice, "unsent", %{})["delivery"]["phase"] == "notice"
    assert step.(notice, "unknown", %{})["delivery"]["phase"] == "unknown"
    sent = step.(notice, "sent", %{"message_id" => 45})
    assert sent["delivery"]["message_id"] == 45 and sent["reason"] == "delivered"
    assert NativeDelivery.pending(%{"a" => sent}, c.admission.settings.project, "scope") == nil
  end
end
