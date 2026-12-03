# Modified for Software Factory.

defmodule SymphonyElixir.Codex.DynamicTool do
  @moduledoc """
  Dispatches client-side tool calls to the configured tracker adapter.
  """

  alias SymphonyElixir.{Config, Tracker, WorkflowReporting}

  @spec execute(String.t() | nil, term(), map(), keyword()) :: map()
  def execute(tool, arguments, binding, opts \\ []) do
    Tracker.execute_bound_agent_tool(binding, tool, arguments, opts)
  end

  @spec report_spec() :: map()
  def report_spec do
    strings = ~w(stage occurrence_id outcome requester_id responder_id question request_id revision kind handle receipt_id)
    fields = Map.new(strings, &{&1, %{"type" => "string"}})
    detail = %{"type" => "string", "maxLength" => WorkflowReporting.max_stage_detail_bytes()}

    %{
      "type" => "function",
      "name" => "symphony_report",
      "description" => "Report a workflow stage, wait or owner reply to the Symphony host. Follow the coordinator instructions for each operation.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["type"],
        "properties" =>
          Map.merge(fields, %{
            "type" => %{
              "type" => "string",
              "enum" => ~w(stage_enter stage_finish verification_retry wait_open wait_close owner_ask answer_read answer_ack)
            },
            "reason" => Map.put(detail, "description", "Single-line public cause. Required for a failed or blocked stage."),
            "next_action" => Map.put(detail, "description", "Single-line public next step for a failed, interrupted, or blocked stage."),
            "options" => %{
              "type" => "array",
              "items" => %{
                "type" => "object",
                "required" => ~w(number label description),
                "additionalProperties" => false,
                "properties" => %{
                  "number" => %{"type" => "integer"},
                  "label" => %{"type" => "string"},
                  "description" => %{"type" => "string"}
                }
              }
            },
            "recommendation" => %{"type" => "integer"}
          })
      }
    }
  end

  @spec bind(Config.Schema.t()) :: map()
  def bind(settings \\ Config.settings!()) do
    Tracker.bind_agent_tools(settings)
  end
end
