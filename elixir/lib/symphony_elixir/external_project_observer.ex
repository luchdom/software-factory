defmodule SymphonyElixir.ExternalProjectObserver do
  @moduledoc """
  Replaces the native scheduler for externally controlled projects. Only the controller can dispatch.
  Snapshots read a cache so host identity checks never call back into the controller.
  """

  use GenServer

  alias SymphonyElixir.{ExternalProjectControl, OperatorScope}
  alias SymphonyElixirWeb.ObservabilityPubSub

  @offline %{available: false, selected: false, intake: nil, revision: nil, run: nil, next_action: nil}
  @unbound %{scope: nil, project: nil, status: @offline}
  @totals %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @impl true
  def init(_opts) do
    send(self(), :poll)
    {:ok, @unbound}
  end

  @impl true
  def handle_info(:poll, state) do
    next = refresh(state)
    Process.send_after(self(), :poll, 2_000)
    {:noreply, next}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_cast(:refresh, state), do: {:noreply, refresh(state)}

  def handle_cast(_message, state), do: {:noreply, state}

  defp refresh(previous) do
    scope = OperatorScope.observation_id()

    next =
      case ExternalProjectControl.project(scope) do
        {:ok, project} ->
          status =
            case ExternalProjectControl.status(project) do
              {:ok, observation} -> observation
              {:error, _} -> @offline
            end

          %{scope: scope, project: project, status: status}

        _ ->
          @unbound
      end

    if next != previous, do: ObservabilityPubSub.broadcast_update()
    next
  end

  @impl true
  def handle_call(:snapshot, _from, state) do
    verified = if ExternalProjectControl.project(state.scope) == {:ok, state.project}, do: state, else: @unbound
    status = verified.status

    snapshot = %{
      intake_owner: "external",
      project_id: verified.project,
      external_control: status,
      scope_id: verified.scope,
      diagnostic_scope: :unavailable,
      running: [],
      retrying: [],
      blocked: [],
      codex_totals: @totals,
      rate_limits: nil,
      operator: %{paused: status.intake != "enabled", error: if(!status.available, do: :controller_unavailable), holds: %{}, instructions: %{}},
      queue_review: %{status: "disabled", message: "The external controller manages project intake."},
      polling: %{checking?: false, next_poll_in_ms: nil, poll_interval_ms: nil}
    }

    {:reply, snapshot, state}
  end

  def handle_call(:request_refresh, _from, state), do: {:reply, :unavailable, state}
  def handle_call(_native_operation, _from, state), do: {:reply, {:error, :externally_managed}, state}
end
