defmodule SymphonyElixirWeb.FactoryRequests do
  @moduledoc false

  use Phoenix.Component
  import SymphonyElixirWeb.FactoryComponents
  alias SymphonyElixir.OperatorDecision

  @spec legacy(map() | nil, [map()]) :: [map()]
  def legacy(item, operations), do: legacy(item, operations, :current)

  @spec legacy(map() | nil, [map()], String.t() | :current | :memory | nil) :: [map()]
  def legacy(nil, _operations, _expected), do: []

  def legacy(item, operations, expected) do
    current =
      if item.state_type == "backlog" && !item.comments_incomplete && item.decision do
        options = if expected == :current, do: [], else: [expected_scope: expected]

        address =
          case OperatorDecision.address(item, options) do
            {:ok, %{"scope" => id} = address} when expected in [:current, id] -> address
            _ -> nil
          end

        %{
          address: address,
          issue_id: item.id,
          identifier: item.identifier,
          kind: :legacy,
          request_id: item.decision.id,
          revision: item.workpad_updated_at,
          question: item.decision.question,
          options: item.decision.options,
          recommended: item.decision.recommended,
          status: :open,
          answer_allowed: is_map(address),
          receipt: nil
        }
      end

    saved = Enum.filter(operations, &(&1.issue_id == item.id))

    [current | saved]
    |> Enum.reject(&is_nil/1)
    |> Enum.reverse()
    |> Enum.sort_by(&{&1.revision || "", if(&1[:operation_id], do: 1, else: 0)}, :desc)
    |> Enum.uniq_by(&{&1.request_id, &1.revision})
    |> Enum.map(&present/1)
  end

  @spec present(map() | nil) :: map() | nil
  def present(nil), do: nil

  def present(request) do
    receipt = request[:receipt]
    label = state_label(request)
    family = draft_family(request)
    scope = request[:scope] || address_scope(request[:address])
    dom_id = "owner-" <> draft_key({scope, family, request.revision})

    Map.merge(request, %{
      draft_family: family,
      dom_id: dom_id,
      requester: request[:requester] || if(request.kind == :legacy, do: "Saved Workpad", else: "Coordinator"),
      responder: request[:responder] || "Owner",
      label: label,
      tone: if(receipt, do: "resolved", else: "owner"),
      icon: if(receipt, do: "check-circle", else: "person"),
      action: action_label(request),
      fingerprint: fingerprint(request)
    })
  end

  @spec draft_family(map()) :: String.t()
  def draft_family(request), do: draft_key({request.kind, request.issue_id, request.request_id})

  defp draft_key(value) do
    :crypto.hash(:sha256, :erlang.term_to_binary(value)) |> Base.url_encode64(padding: false) |> binary_part(0, 20)
  end

  defp address_scope(%{"scope" => scope}), do: scope
  defp address_scope(_), do: nil

  defp action_label(%{status: status, kind: kind} = request) when status in [:open, :held] do
    cond do
      request[:answer_allowed] == false -> "View request"
      kind == :written -> "Answer question"
      true -> "Review decision"
    end
  end

  defp action_label(_request), do: "View request"

  @spec fingerprint(map()) :: String.t()
  def fingerprint(request) do
    request
    |> Map.take([:address, :hold_id, :operation_id])
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end

  defp state_label(%{status: :open}), do: "Waiting for owner"
  defp state_label(%{status: :held}), do: "Held · Waiting for owner"
  defp state_label(%{status: :answer_saved, delivery: :held}), do: "Answer saved · Waiting for next run"
  defp state_label(%{status: :answer_saved, kind: :legacy}), do: "Answer saved"
  defp state_label(%{status: :answer_saved}), do: "Answer saved · Waiting for worker"
  defp state_label(%{status: :queued, kind: :legacy}), do: "Answer saved"
  defp state_label(%{status: :queued}), do: "Next run queued"
  defp state_label(%{status: :acknowledged}), do: "Reply received"
  defp state_label(%{status: :unconfirmed}), do: "Answer status unconfirmed"
  defp state_label(%{status: :checking}), do: "Checking answer status"
  defp state_label(%{status: :conflict, receipt: %{} = _receipt}), do: "Answer saved · Workpad changed"
  defp state_label(%{status: :conflict}), do: "The Workpad changed"
  defp state_label(_), do: "Waiting for a reply"

  attr(:request, :map, required: true)
  attr(:project, :string, required: true)
  attr(:writable, :boolean, required: true)
  attr(:fresh, :boolean, required: true)
  attr(:intake, :string, default: nil)
  attr(:linear_state, :string, default: nil)
  attr(:busy, :atom, default: nil)
  attr(:error, :string, default: nil)
  attr(:draft, :map, default: %{})
  attr(:discard_draft, :boolean, default: false)
  attr(:scope_token, :string, default: "")

  @spec request_dialog(map()) :: Phoenix.LiveView.Rendered.t()
  def request_dialog(assigns) do
    request = assigns.request
    can_answer = assigns.writable && assigns.fresh && request[:answer_allowed] == true && !request[:receipt]

    assigns =
      assign(assigns,
        request_title: if(request[:tone] == "agent", do: "Agent request", else: "Owner request"),
        can_answer: can_answer,
        drafted_answer: valid_draft?(request, assigns.draft["answer"])
      )

    ~H"""
    <.dialog id={"factory-request-#{@request.dom_id}"} title={@request_title} type="request" close="close_request">
      <div :if={@discard_draft || @request[:receipt]} id={"discard-#{@request.dom_id}"} phx-hook="DiscardOwnerDraft"
        data-draft-family={@request[:draft_family]} data-draft-revision={@request[:revision]} hidden></div>
      <div class="request-origin">
        <.icon name={@request.icon} size={18} />
        <p>{@project}<span :if={@request[:identifier]}> · {@request.identifier}</span><span :if={@request[:kind] == :legacy}> · Saved Workpad</span></p>
      </div>
      <p class="request-context">{@request.question}</p>
      <p :if={@request[:requester]} class="request-origin">{@request.requester} → {@request.responder}</p>
      <p :if={@request[:attempt_id]} class="meta request-context">Attempt <code class="mono">{@request.attempt_id}</code></p>
      <div class="factory-result" role="status" tabindex="-1" data-dialog-result>
        <strong>{if @busy, do: pending_label(@busy), else: @request.label}</strong>
        <p :if={@request[:detail]} class="meta">{@request.detail}</p>
        <p :if={!@fresh} class="meta">The request changed or could not be refreshed. Reopen the current request before acting.</p>
        <p class="meta" id="factory-request-error" hidden={is_nil(@error)}>{@error}</p>
      </div>
      <.receipt :if={@request[:receipt]} request={@request} />
      <dl :if={@request[:kind] == :legacy && @request[:operation_id]} class="issue-facts factory-request-facts">
        <dt>Workpad</dt><dd>{workpad_label(@request[:workpad])}</dd>
        <dt>Tracker queue</dt><dd>{queue_label(@request[:queue])}</dd>
      </dl>
      <dl :if={@request[:hold_id] || @request[:delivery] == :successor} class="issue-facts factory-request-facts">
        <dt>Intake</dt><dd>{@intake || "Unavailable"}</dd>
        <dt>Linear status</dt><dd>{@linear_state || "Unavailable"}</dd>
      </dl>
      <p :if={@request[:status] == :held && !@request[:receipt]} class="meta">Save an answer to queue the next run.</p>
      <.form :if={@can_answer} for={%{}} id={"factory-reply-#{@request.dom_id}"} phx-submit="save_answer" phx-change="request_draft"
        aria-busy={to_string(@busy != nil)} class="factory-request-answer"
        phx-hook="FactoryDraft" data-draft-family={@request.draft_family} data-draft-revision={@request.revision}
        data-draft-category={if @request.kind == :legacy, do: "legacy", else: "native"}>
        <input type="hidden" name="fingerprint" value={@request.fingerprint} />
        <input type="hidden" name="request" value={@request.dom_id} />
        <input type="hidden" name="scope" value={@scope_token} />
        <div :if={@request[:kind] == :written} class="written-answer">
          <label for={"factory-written-#{@request.dom_id}"}>Your answer</label>
          <textarea id={"factory-written-#{@request.dom_id}"} name="answer" autofocus maxlength="8000" required
            aria-describedby="factory-answer-hint factory-request-error" rows="3">{@draft["answer"]}</textarea>
          <span id="factory-answer-hint" class="meta">Required · Up to 8,000 UTF-8 bytes</span>
        </div>
        <fieldset :if={@request[:kind] != :written} class="decision-options" disabled={@busy != nil}>
          <legend class="sr-only">Choose one answer</legend>
          <label :for={option <- @request.options} class="decision-option">
            <input name="answer" type="radio" value={option.id} checked={@draft["answer"] == option.id} required />
            <span class="choice-copy">
              <span class="choice-label"><strong>{option.id}. {option.label}</strong><span :if={option.id == @request.recommended} class="recommended">Recommended</span></span>
              <span class="choice-description">{option.description}</span>
            </span>
          </label>
        </fieldset>
        <button type="submit" class="button button-primary" disabled={@busy != nil || !@drafted_answer} phx-disable-with="Saving answer…">Save answer</button>
      </.form>
      <p :if={@request[:answer_allowed] == false && !@request[:receipt] && @request[:status] in [:open, :held]} class="meta">
        The runtime has not verified an eligible reply for this request.
      </p>
      <p :if={!@writable && @request[:tone] == "owner"} class="meta">Read-only · Use the local operator browser or paired Telegram.</p>
      <button :if={@writable && @fresh && @request[:queue_allowed]} type="button" class="button button-primary" phx-click="queue_request" phx-value-scope={@scope_token}
        phx-value-fingerprint={@request.fingerprint} disabled={@busy != nil} phx-disable-with="Queuing…">Queue next run</button>
      <button :if={@writable && @fresh && @request[:operation_id] && @request[:status] in [:unconfirmed, :answer_saved]}
        type="button" class="button" phx-click="check_answer" phx-value-scope={@scope_token} phx-value-fingerprint={@request.fingerprint} disabled={@busy != nil}
        phx-disable-with="Checking answer status…">Check answer status</button>
    </.dialog>
    """
  end

  attr(:request, :map, required: true)

  defp receipt(assigns) do
    ~H"""
    <div class="decision-saved" data-receipt>
      <.icon name="check-circle" size={18} />
      <strong>{receipt_answer(@request)}</strong>
      <p>{source(@request.receipt.source)}
        <span :if={@request.receipt.recorded_at}> · <time datetime={@request.receipt.recorded_at}>{@request.receipt.recorded_at}</time></span>
      </p>
      <p>Receipt <code class="mono">{@request.receipt.id}</code></p>
    </div>
    """
  end

  defp valid_draft?(%{kind: :written}, text) when is_binary(text), do: byte_size(text) <= 8_000 && String.trim(text) != ""
  defp valid_draft?(%{options: options}, answer) when is_binary(answer), do: Enum.any?(options, &(&1.id == answer))
  defp valid_draft?(_request, _answer), do: false

  defp receipt_answer(request) do
    answer = request.receipt.answer

    case Enum.find(request[:options] || [], &(&1.id == answer)) do
      %{label: label} -> "#{answer}. #{label}"
      _ -> answer
    end
  end

  defp source("telegram"), do: "Paired Telegram"
  defp source("browser"), do: "Local browser"
  defp source(_), do: "Source unavailable"

  defp pending_label(:save_answer), do: "Saving answer"
  defp pending_label(:queue_request), do: "Queuing next run"
  defp pending_label(_), do: "Checking answer status"

  defp workpad_label(:confirmed), do: "Confirmed"
  defp workpad_label(:pending), do: "Confirmation pending"
  defp workpad_label(:changed), do: "Changed after the saved answer"
  defp workpad_label(_), do: "Confirmation unavailable"

  defp queue_label(:confirmed), do: "Moved to Todo"
  defp queue_label(:pending), do: "Checking queue status"
  defp queue_label(:changed), do: "Tracker changed after the saved answer"
  defp queue_label(_), do: "No confirmed transition"
end
