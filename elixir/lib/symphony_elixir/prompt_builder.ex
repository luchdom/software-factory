# Modified for Software Factory.

defmodule SymphonyElixir.PromptBuilder do
  @moduledoc """
  Builds agent prompts from normalized tracker work item data.
  """

  alias SymphonyElixir.{Config, Workflow}

  @render_opts [strict_variables: true, strict_filters: true]

  @spec build_prompt(SymphonyElixir.Tracker.Issue.t(), keyword()) :: String.t()
  def build_prompt(issue, opts \\ []) do
    template =
      Keyword.get_lazy(opts, :workflow, &Workflow.current/0)
      |> prompt_template!()
      |> parse_template!()

    reporting = Keyword.get(opts, :workflow_reporting, %{"available" => false, "stages" => [], "first_stage" => nil})
    {handle, reporting} = Map.pop(reporting, "reply_handle")

    rendered =
      template
      |> Solid.render!(
        Map.merge(
          %{
            "attempt" => Keyword.get(opts, :attempt),
            "issue" => issue |> Map.from_struct() |> to_solid_map(),
            "workflow_reporting" => reporting
          },
          Keyword.get(opts, :project_context, %{})
        ),
        @render_opts
      )
      |> IO.iodata_to_binary()

    pending_reply_instructions(handle) <> rendered
  end

  defp pending_reply_instructions(handle) when is_binary(handle) do
    """
    The host authorized this attempt to resume one request. Call `answer_read`
    with handle `#{handle}`, then acknowledge the returned receipt using
    `answer_ack`. Read and acknowledge it before continuing the issue.

    """
  end

  defp pending_reply_instructions(_handle), do: ""

  defp prompt_template!({:ok, %{prompt_template: _}} = workflow), do: Config.workflow_prompt(workflow)

  defp prompt_template!({:error, reason}) do
    raise RuntimeError, "workflow_unavailable: #{inspect(reason)}"
  end

  defp parse_template!(prompt) when is_binary(prompt) do
    Solid.parse!(prompt)
  rescue
    error ->
      reraise %RuntimeError{
                message: "template_parse_error: #{Exception.message(error)} template=#{inspect(prompt)}"
              },
              __STACKTRACE__
  end

  defp to_solid_map(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), to_solid_value(value)} end)
  end

  defp to_solid_value(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp to_solid_value(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp to_solid_value(%Date{} = value), do: Date.to_iso8601(value)
  defp to_solid_value(%Time{} = value), do: Time.to_iso8601(value)
  defp to_solid_value(%_{} = value), do: value |> Map.from_struct() |> to_solid_map()
  defp to_solid_value(value) when is_map(value), do: to_solid_map(value)
  defp to_solid_value(value) when is_list(value), do: Enum.map(value, &to_solid_value/1)
  defp to_solid_value(value), do: value
end
