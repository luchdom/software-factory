defmodule SymphonyElixir.OperatorRequest do
  @moduledoc """
  Pure transitions for owner requests and their issue-local dispatch holds.
  The orchestrator commits the request and hold in the same state update.
  """

  alias SymphonyElixir.OperatorDecision

  @static ~w(project_id issue_id identifier workspace workflow_id definition_id)
  @attempt @static ++ ["attempt_id"]
  @root @attempt ++ ~w(thread_id port_id)
  @call_keys ~w(call_id rpc_id turn_id)
  @phases ~w(live held queued successor acknowledged)

  @spec open(map(), map(), map(), map(), nil | :automatic_verification) :: {:ok, map(), map()} | {:error, atom()}
  def open(operator, binding, args, call, purpose \\ nil) when purpose in [nil, :automatic_verification] do
    id = binding["issue_id"]
    current = requests(operator)[id]
    args = apply_open_defaults(current, binding, call, args)
    purpose = if purpose, do: Atom.to_string(purpose)
    previous_purpose = current["purpose"]

    with true <- complete?(binding, @root ++ ["turn_id"]) and valid_call?(call, binding["turn_id"]),
         {:ok, question} <- validate_question(args),
         true <- valid_purpose?(purpose, question) do
      case current do
        %{"phase" => "live", "source" => ^binding, "question" => ^question, "call" => ^call} = request when previous_purpose == purpose ->
          {:ok, operator, request}

        current ->
          open_request(operator, binding, question, call, purpose, current)
      end
    else
      _ -> {:error, :invalid_owner_request}
    end
  end

  defp apply_open_defaults(%{"phase" => "live", "source" => binding, "call" => call, "question" => question}, binding, call, args)
       when is_map(args) do
    args |> Map.put_new("request_id", question["id"]) |> Map.put_new("revision", question["revision"])
  end

  defp apply_open_defaults(_current, _binding, _call, args), do: args

  defp open_request(operator, binding, question, call, purpose, current) do
    id = binding["issue_id"]

    cond do
      current != nil and current["phase"] != "acknowledged" ->
        {:error, :owner_request_already_open}

      Map.has_key?(operator.holds, id) ->
        {:error, :issue_held}

      true ->
        request = %{
          "phase" => "live",
          "source" => binding,
          "question" => question,
          "call" => call,
          "recipient" => Map.take(binding, @root),
          "hold_id" => random_id(),
          "handle" => random_id(),
          "history" => previous_requests(current)
        }

        request = if purpose, do: Map.put(request, "purpose", purpose), else: request
        operator = put_in(operator.holds[id], owner_hold(request))
        {:ok, put_request(operator, id, request), request}
    end
  end

  defp previous_requests(nil), do: []
  defp previous_requests(current), do: [Map.delete(current, "history") | Map.get(current, "history", [])]

  @spec submit(map(), map(), :browser | :telegram) :: {:ok, map(), map()} | {:error, atom()}
  def submit(operator, %{"address" => address, "answer" => answer}, source) when source in [:browser, :telegram] do
    with {:ok, request} <- addressed(operator, address),
         :ok <- reply_allowed(operator, request),
         {:ok, answer} <- validate_answer(request["question"], answer) do
      save_answer(operator, request, answer, source)
    end
  end

  def submit(_operator, _params, _source), do: {:error, :invalid_owner_reply}

  defp reply_allowed(_operator, %{"receipt" => receipt}) when is_map(receipt), do: :ok

  defp reply_allowed(operator, %{"phase" => phase} = request) when phase in ["live", "held"] do
    if matching_hold?(operator, request), do: :ok, else: {:error, :request_hold_changed}
  end

  defp reply_allowed(_operator, _request), do: {:error, :stale_owner_request}

  defp save_answer(operator, %{"receipt" => receipt} = request, _answer, _source) when is_map(receipt),
    do: {:ok, operator, request}

  defp save_answer(operator, request, answer, source) do
    receipt = %{"id" => random_id(), "answer" => answer, "source" => Atom.to_string(source), "recorded_at" => timestamp()}
    request = Map.put(request, "receipt", receipt)
    request = if request["phase"] == "live", do: Map.put(request, "delivered_to", request["recipient"]), else: request
    {:ok, put_request(operator, request["source"]["issue_id"], request), request}
  end

  @spec hold(map(), String.t(), String.t()) :: {:ok, map(), map() | nil} | {:error, atom()}
  def hold(operator, issue_id, detail \\ "Worker exited before acknowledging the owner reply") do
    case requests(operator)[issue_id] do
      %{"phase" => phase} = request when phase in ["live", "successor"] ->
        recover(operator, request, detail)

      request ->
        {:ok, operator, request}
    end
  end

  @spec revoke_queue(map(), String.t(), String.t()) :: {:ok, map(), map() | nil} | {:error, atom()}
  def revoke_queue(operator, issue_id, detail) do
    case requests(operator)[issue_id] do
      %{"phase" => "queued"} = request -> recover(operator, request, detail)
      request -> {:ok, operator, request}
    end
  end

  defp recover(operator, request, detail) do
    if matching_hold?(operator, request) do
      issue_id = request["source"]["issue_id"]
      last_attempt = request["recipient"]["attempt_id"] || request["last_attempt_id"]

      request = %{
        request
        | "phase" => "held",
          "hold_id" => random_id(),
          "recipient" => nil
      }

      request = request |> Map.put("last_attempt_id", last_attempt) |> Map.delete("delivered_to")
      operator = put_in(operator.holds[issue_id], Map.put(owner_hold(request), "detail", detail))
      {:ok, put_request(operator, issue_id, request), request}
    else
      {:error, :request_hold_changed}
    end
  end

  @spec queue(map(), map(), map()) :: {:ok, map(), map()} | {:error, atom()}
  def queue(operator, %{"address" => address, "hold_id" => hold_id}, binding) do
    with {:ok, request} <- addressed(operator, address),
         true <- hold_id == request["hold_id"] and matching_hold?(operator, request),
         true <- same_binding?(request["source"], binding, @static) do
      authorize(operator, request)
    else
      _ -> {:error, :stale_owner_hold}
    end
  end

  def queue(_operator, _params, _binding), do: {:error, :stale_owner_hold}

  defp authorize(operator, %{"phase" => "queued"} = request), do: {:ok, operator, request}

  defp authorize(operator, %{"phase" => "held", "receipt" => receipt} = request) when is_map(receipt) do
    request = %{request | "phase" => "queued"}
    {:ok, put_request(operator, request["source"]["issue_id"], request), request}
  end

  defp authorize(_operator, %{"phase" => "held"}), do: {:error, :owner_reply_required}
  defp authorize(_operator, _request), do: {:error, :stale_owner_hold}

  @spec unresolved?(map(), String.t()) :: boolean()
  def unresolved?(operator, issue_id) do
    case requests(operator)[issue_id] do
      %{"phase" => phase} -> phase != "acknowledged"
      _ -> false
    end
  end

  @spec dispatchable?(map(), String.t()) :: boolean()
  def dispatchable?(operator, issue_id) do
    case requests(operator)[issue_id] do
      %{"phase" => "queued", "receipt" => receipt} = request when is_map(receipt) -> matching_hold?(operator, request)
      %{"phase" => phase} when phase != "acknowledged" -> false
      _ -> true
    end
  end

  @spec consume(map(), map()) :: {:ok, map(), String.t() | nil} | {:error, atom()}
  def consume(operator, binding) do
    id = binding["issue_id"]

    case requests(operator)[id] do
      %{"phase" => "queued"} = request ->
        if matching_hold?(operator, request) and verified_successor?(request, binding) do
          request = %{request | "phase" => "successor", "recipient" => Map.take(binding, @attempt), "handle" => random_id()}
          {:ok, put_request(operator, id, request), request["handle"]}
        else
          {:error, :stale_owner_hold}
        end

      %{"phase" => phase} when phase != "acknowledged" ->
        {:error, :owner_reply_pending}

      _ ->
        {:ok, operator, nil}
    end
  end

  defp verified_successor?(request, binding) do
    same_binding?(request["source"], binding, @static) and complete?(binding, @attempt) and
      binding["attempt_id"] not in [request["source"]["attempt_id"], request["last_attempt_id"]]
  end

  @spec bind(map(), map()) :: {:ok, map(), map() | nil} | {:error, atom()}
  def bind(operator, binding) do
    id = binding["issue_id"]

    case requests(operator)[id] do
      %{"phase" => "successor", "recipient" => recipient} = request ->
        if complete?(binding, @root) and matching_hold?(operator, request) and
             Map.take(binding, Map.keys(recipient)) == recipient do
          request = %{request | "recipient" => Map.take(binding, @root)}
          {:ok, put_request(operator, id, request), request}
        else
          {:error, :owner_request_binding_changed}
        end

      _ ->
        {:ok, operator, nil}
    end
  end

  @spec read(map(), map(), String.t()) :: {:ok, map(), map()} | {:error, atom()}
  def read(operator, binding, handle) do
    with {:ok, request} <- bound_request(operator, binding, handle),
         %{"phase" => phase, "receipt" => receipt} when phase in ["successor", "acknowledged"] <- request do
      operator = if phase == "acknowledged", do: operator, else: deliver_to_recipient(operator, binding["issue_id"], request)
      {:ok, operator, %{"handle" => handle, "receipt" => receipt}}
    else
      _ -> {:error, :owner_receipt_unavailable}
    end
  end

  defp deliver_to_recipient(operator, issue_id, request),
    do: put_request(operator, issue_id, Map.put(request, "delivered_to", request["recipient"]))

  @spec ack(map(), map(), String.t(), String.t()) :: {:ok, map(), map()} | {:error, atom()}
  def ack(operator, binding, handle, receipt_id) when is_binary(receipt_id) do
    with {:ok, request} <- bound_request(operator, binding, handle),
         true <- request["delivered_to"] == request["recipient"],
         %{"id" => ^receipt_id} <- request["receipt"] do
      acknowledge(operator, request, receipt_id)
    else
      _ -> {:error, :owner_receipt_unavailable}
    end
  end

  def ack(_operator, _binding, _handle, _receipt), do: {:error, :owner_receipt_unavailable}

  defp acknowledge(operator, %{"phase" => "acknowledged"} = request, receipt_id),
    do: {:ok, operator, acknowledgement(request, receipt_id)}

  defp acknowledge(operator, request, receipt_id) do
    id = request["source"]["issue_id"]
    request = %{request | "phase" => "acknowledged"} |> Map.put("acknowledged_at", timestamp())
    operator = Map.update!(operator, :holds, &Map.delete(&1, id))
    {:ok, put_request(operator, id, request), acknowledgement(request, receipt_id)}
  end

  defp acknowledgement(request, receipt_id) do
    %{
      "handle" => request["handle"],
      "receipt_id" => receipt_id,
      "acknowledged_at" => request["acknowledged_at"],
      "occurrence_id" => request["question"]["occurrence_id"],
      "source_attempt_id" => request["source"]["attempt_id"],
      "request_id" => request["question"]["id"],
      "revision" => request["question"]["revision"]
    }
  end

  defp bound_request(operator, binding, handle) when is_map(binding) and is_binary(handle) do
    case request_from_handle(requests(operator)[binding["issue_id"]], handle) do
      %{"handle" => ^handle, "recipient" => recipient, "phase" => phase} = request
      when phase in ["live", "successor", "acknowledged"] and is_map(recipient) ->
        if complete?(binding, @root) and recipient == Map.take(binding, @root) and
             (phase == "acknowledged" or matching_hold?(operator, request)) do
          {:ok, request}
        else
          {:error, :owner_receipt_unavailable}
        end

      _ ->
        {:error, :owner_receipt_unavailable}
    end
  end

  defp bound_request(_operator, _binding, _handle), do: {:error, :owner_receipt_unavailable}

  defp request_from_handle(%{"handle" => handle} = request, handle), do: request
  defp request_from_handle(%{"history" => history}, handle), do: Enum.find(history, &(&1["handle"] == handle))
  defp request_from_handle(_request, _handle), do: nil

  @spec view(map()) :: %{String.t() => map()}
  def view(operator) do
    Map.new(requests(operator), fn {id, request} ->
      history = request |> Map.get("history", []) |> Enum.map(&request_view(operator, &1))
      {id, Map.put(request_view(operator, request), :history, history)}
    end)
  end

  defp request_view(operator, request) do
    question = request["question"]
    receipt = request["receipt"]
    phase = request["phase"]
    {answer_allowed, queue_allowed} = request_controls(operator, request)

    %{
      address: address(request),
      request_id: question["id"],
      revision: question["revision"],
      occurrence_id: question["occurrence_id"],
      issue_id: request["source"]["issue_id"],
      identifier: request["source"]["identifier"],
      source_attempt_id: request["source"]["attempt_id"],
      attempt_id: get_in(request, ["recipient", "attempt_id"]) || request["last_attempt_id"] || request["source"]["attempt_id"],
      question: question["question"],
      kind: if(question["kind"] == "written", do: :written, else: :numbered),
      options: Enum.map(question["options"], &%{id: &1["id"], label: &1["label"], description: &1["description"]}),
      recommended: question["recommended"],
      receipt: receipt_view(receipt),
      hold_id: if(phase != "acknowledged", do: request["hold_id"]),
      status: public_status(phase, receipt),
      delivery: delivery(phase),
      detail: if(phase in ["held", "queued"], do: get_in(operator.holds, [request["source"]["issue_id"], "detail"])),
      queue_allowed: queue_allowed,
      answer_allowed: answer_allowed,
      acknowledged_at: request["acknowledged_at"]
    }
  end

  defp request_controls(operator, request) do
    usable? = matching_hold?(operator, request)
    saved? = request["receipt"] != nil
    phase = request["phase"]
    {usable? and not saved? and phase in ["live", "held"], usable? and saved? and phase == "held"}
  end

  defp receipt_view(nil), do: nil

  defp receipt_view(receipt) do
    %{id: receipt["id"], answer: receipt["answer"], source: receipt["source"], recorded_at: receipt["recorded_at"]}
  end

  defp public_status("acknowledged", _receipt), do: :acknowledged
  defp public_status("queued", _receipt), do: :queued
  defp public_status(_phase, receipt) when is_map(receipt), do: :answer_saved
  defp public_status("held", nil), do: :held
  defp public_status("live", nil), do: :open

  defp delivery("live"), do: :live
  defp delivery("held"), do: :held
  defp delivery("queued"), do: :held
  defp delivery("successor"), do: :successor
  defp delivery("acknowledged"), do: :acknowledged

  defp addressed(operator, %{"issue_id" => id} = expected) when is_binary(id) do
    request = requests(operator)[id]
    if request != nil and expected == address(request), do: {:ok, request}, else: {:error, :stale_owner_request}
  end

  defp addressed(_operator, _address), do: {:error, :stale_owner_request}

  defp address(request) do
    Map.take(request["source"], @attempt)
    |> Map.merge(%{
      "request_id" => request["question"]["id"],
      "revision" => request["question"]["revision"],
      "hold_id" => request["hold_id"]
    })
  end

  defp owner_hold(request) do
    %{
      "identifier" => request["source"]["identifier"],
      "reason" => "awaiting_owner_reply",
      "owner_request_id" => request["question"]["id"],
      "hold_id" => request["hold_id"],
      "held_at" => timestamp()
    }
  end

  defp matching_hold?(operator, request) do
    hold = operator.holds[request["source"]["issue_id"]]

    hold != nil and hold["reason"] == "awaiting_owner_reply" and hold["hold_id"] == request["hold_id"] and
      hold["owner_request_id"] == request["question"]["id"]
  end

  defp requests(operator), do: Map.get(operator, :owner_requests, %{})

  defp put_request(operator, id, request),
    do: Map.put(operator, :owner_requests, Map.put(requests(operator), id, request))

  @spec valid_store?(map(), map()) :: boolean()
  def valid_store?(requests, holds) when is_map(requests) and is_map(holds) do
    operator = %{holds: holds, owner_requests: requests}

    Enum.all?(requests, &valid_stored_requests?(operator, &1)) and
      Enum.all?(holds, &valid_stored_hold?(operator, &1))
  end

  def valid_store?(_requests, _holds), do: false

  defp valid_stored_requests?(operator, {id, request}) when is_map(request) do
    history = Map.get(request, "history", [])

    valid_stored_request?(operator, id, request) and is_list(history) and
      Enum.all?(history, fn
        %{"phase" => "acknowledged"} = previous -> valid_stored_request?(operator, id, previous)
        _ -> false
      end)
  end

  defp valid_stored_requests?(_operator, _entry), do: false

  defp valid_stored_hold?(operator, {id, %{"reason" => "awaiting_owner_reply"}}) do
    case requests(operator)[id] do
      %{"phase" => phase} = request when phase != "acknowledged" -> matching_hold?(operator, request)
      _ -> false
    end
  end

  defp valid_stored_hold?(_operator, _hold), do: true

  defp valid_stored_request?(operator, id, %{"phase" => phase, "source" => source, "question" => question} = request)
       when phase in @phases and is_map(source) and is_map(question) do
    source["issue_id"] == id and complete?(source, @root ++ ["turn_id"]) and valid_call?(request["call"], source["turn_id"]) and
      valid_saved_question?(question, request["purpose"]) and identifier?(request["handle"]) and identifier?(request["hold_id"]) and
      valid_progress?(operator, request)
  end

  defp valid_stored_request?(_operator, _id, _request), do: false

  defp valid_purpose?(nil, _question), do: true
  defp valid_purpose?("automatic_verification", %{"kind" => "numbered", "options" => [_, _]}), do: true
  defp valid_purpose?(_purpose, _question), do: false

  defp valid_saved_question?(question, purpose) do
    args = %{
      "kind" => question["kind"],
      "question" => question["question"],
      "request_id" => question["id"],
      "revision" => question["revision"],
      "occurrence_id" => question["occurrence_id"],
      "options" => question["options"],
      "recommended" => question["recommended"]
    }

    valid_purpose?(purpose, question) and match?({:ok, ^question}, validate_question(args))
  end

  defp valid_progress?(operator, %{"phase" => "live"} = request) do
    recipient = request["recipient"]

    matching_hold?(operator, request) and recipient == Map.take(request["source"], @root) and
      if request["receipt"] == nil,
        do: request["delivered_to"] == nil,
        else: valid_receipt?(request["question"], request["receipt"]) and request["delivered_to"] == recipient
  end

  defp valid_progress?(operator, %{"phase" => phase} = request) when phase in ["held", "queued"] do
    matching_hold?(operator, request) and request["recipient"] == nil and request["delivered_to"] == nil and
      ((phase == "held" and request["receipt"] == nil) or valid_receipt?(request["question"], request["receipt"]))
  end

  defp valid_progress?(operator, %{"phase" => "successor"} = request) do
    recipient = request["recipient"]

    matching_hold?(operator, request) and valid_receipt?(request["question"], request["receipt"]) and
      successor?(request["source"], recipient) and
      (request["delivered_to"] == nil or (request["delivered_to"] == recipient and complete?(recipient, @root)))
  end

  defp valid_progress?(_operator, %{"phase" => "acknowledged"} = request) do
    recipient = request["recipient"]

    valid_receipt?(request["question"], request["receipt"]) and
      same_binding?(request["source"], recipient, @static) and complete?(recipient, @root) and
      request["delivered_to"] == recipient and valid_time?(request["acknowledged_at"])
  end

  defp successor?(source, recipient) do
    same_binding?(source, recipient, @static) and complete?(recipient, @attempt) and recipient["attempt_id"] != source["attempt_id"] and
      (Enum.sort(Map.keys(recipient)) == Enum.sort(@attempt) or complete?(recipient, @root))
  end

  defp valid_receipt?(question, %{"id" => id, "answer" => answer, "source" => source, "recorded_at" => recorded_at}) do
    identifier?(id) and source in ["browser", "telegram"] and valid_time?(recorded_at) and
      match?({:ok, ^answer}, validate_answer(question, answer))
  end

  defp valid_receipt?(_question, _receipt), do: false

  defp validate_question(%{"kind" => kind, "question" => question, "occurrence_id" => occurrence} = args)
       when kind in ["numbered", "written"] do
    id = args["request_id"] || random_id()
    revision = args["revision"] || random_id()

    with true <- identifier?(id) and identifier?(revision) and identifier?(occurrence),
         true <- is_binary(question) and String.valid?(question) and String.trim(question) != "" and String.length(question) <= 400,
         {:ok, options, recommended} <- validate_options(kind, question, args) do
      {:ok,
       %{
         "id" => id,
         "revision" => revision,
         "occurrence_id" => occurrence,
         "kind" => kind,
         "question" => question,
         "options" => options,
         "recommended" => recommended
       }}
    else
      _ -> {:error, :invalid_owner_request}
    end
  end

  defp validate_question(_args), do: {:error, :invalid_owner_request}

  defp validate_options("written", _question, args) do
    if args["options"] in [nil, []] and args["recommendation"] == nil and args["recommended"] == nil,
      do: {:ok, [], nil},
      else: {:error, :invalid_owner_request}
  end

  defp validate_options("numbered", question, %{"options" => options} = args) when is_list(options) do
    options =
      Enum.map(options, fn
        %{"number" => number} = option -> option |> Map.delete("number") |> Map.put("id", option_id(number))
        option -> option
      end)

    recommended = option_id(args["recommendation"] || args["recommended"])

    case OperatorDecision.validate_numbered(%{"id" => "owner-request", "question" => question, "options" => options, "recommended" => recommended}) do
      {:ok, _validated} -> {:ok, options, recommended}
      error -> error
    end
  end

  defp validate_options(_kind, _question, _args), do: {:error, :invalid_owner_request}

  defp validate_answer(%{"kind" => "numbered", "options" => options}, answer) do
    answer = option_id(answer)
    if Enum.any?(options, &(&1["id"] == answer)), do: {:ok, answer}, else: {:error, :invalid_owner_choice}
  end

  defp validate_answer(%{"kind" => "written"}, answer) when is_binary(answer) and byte_size(answer) <= 8_000 do
    if String.valid?(answer) and String.trim(answer) != "", do: {:ok, answer}, else: {:error, :invalid_owner_reply}
  end

  defp validate_answer(_question, _answer), do: {:error, :invalid_owner_reply}

  defp option_id(number) when is_integer(number), do: Integer.to_string(number)
  defp option_id(number), do: number

  defp valid_call?(%{"rpc_id" => rpc_id} = call, turn_id) when is_integer(rpc_id) or is_binary(rpc_id) do
    Enum.all?(Map.keys(call), &(&1 in @call_keys)) and identifier?(call["call_id"]) and call["turn_id"] == turn_id
  end

  defp valid_call?(_call, _turn_id), do: false

  defp same_binding?(left, right, keys), do: complete?(left, keys) and complete?(right, keys) and Map.take(left, keys) == Map.take(right, keys)

  defp complete?(map, keys) when is_map(map),
    do: Enum.all?(keys, &(is_binary(map[&1]) and String.valid?(map[&1]) and byte_size(map[&1]) in 1..4_096))

  defp complete?(_map, _keys), do: false

  defp identifier?(value), do: is_binary(value) and byte_size(value) in 1..256 and Regex.match?(~r/\A[a-zA-Z0-9_.:-]+\z/, value)

  defp valid_time?(value), do: is_binary(value) and match?({:ok, _, _}, DateTime.from_iso8601(value))
  defp timestamp, do: DateTime.utc_now() |> DateTime.to_iso8601()
  defp random_id, do: :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
end
