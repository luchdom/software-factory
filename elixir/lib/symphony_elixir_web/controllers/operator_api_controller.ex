defmodule SymphonyElixirWeb.OperatorApiController do
  @moduledoc """
  Loopback bearer-authenticated operator status and recovery.
  """

  use Phoenix.Controller, formats: [:json]

  alias Plug.Conn
  alias SymphonyElixir.{OperatorOperations, OperatorStatus, Orchestrator}
  alias SymphonyElixirWeb.Endpoint

  @spec status(Conn.t(), map()) :: Conn.t()
  def status(%{query_params: filters} = conn, _params) do
    respond(conn, OperatorStatus.snapshot(filters, orchestrator()))
  end

  @spec coordinator(Conn.t(), map()) :: Conn.t()
  def coordinator(%{method: "POST", body_params: target} = conn, _params),
    do: respond(conn, Orchestrator.coordinator(orchestrator(), :pickup, target))

  def coordinator(%{query_params: target} = conn, _params),
    do: respond(conn, Orchestrator.coordinator(orchestrator(), :preview, target))

  @spec show(Conn.t(), map()) :: Conn.t()
  def show(%{path_params: %{"id" => id}} = conn, _params) do
    respond(conn, OperatorOperations.get(id, orchestrator()))
  end

  @spec create(Conn.t(), map()) :: Conn.t()
  def create(%{body_params: params} = conn, _params) do
    result = OperatorOperations.submit(params, orchestrator())

    conn =
      case result do
        {:ok, %{"status" => "pending"}} -> put_status(conn, 202)
        _ -> conn
      end

    respond(conn, result)
  end

  @spec not_found(Conn.t(), map()) :: Conn.t()
  def not_found(conn, _params), do: respond(conn, {:error, :not_found})

  defp respond(conn, {:ok, payload}), do: json(conn, payload)

  defp respond(conn, {:error, :operator_call_unconfirmed}) do
    conn
    |> put_status(503)
    |> json(%{error: %{code: :operator_call_unconfirmed, next_action: "poll_operation"}})
  end

  defp respond(conn, {:error, code}) do
    conn
    |> put_status(error_status(code))
    |> json(%{error: %{code: code}})
  end

  defp error_status(:invalid_request), do: 400
  defp error_status(:wrong_scope), do: 403
  defp error_status(:not_found), do: 404
  defp error_status(code) when code in [:operation_conflict, :externally_managed], do: 409
  defp error_status(_code), do: 503

  defp orchestrator, do: Endpoint.config(:orchestrator) || Orchestrator
end
