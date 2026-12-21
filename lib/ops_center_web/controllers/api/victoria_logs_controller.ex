defmodule OpsCenterWeb.Api.VictoriaLogsController do
  @moduledoc """
  B-5113: `POST /api/internal/victorialogs/select-password`, how Ansible's
  `victorialogs` role hands the vault's select password to ops center
  (`OpsCenter.VictoriaLogs.SelectPassword`).

  The shared internal bearer only (the credential Ansible holds); a
  capability grant is a VM's credential and is refused. The response names the
  outcome, never the value, and nothing here logs it.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.VictoriaLogs.SelectPassword

  require Logger

  def select_password(%{assigns: %{internal_grant: _grant}} = conn, _params) do
    conn |> put_status(:forbidden) |> json(%{error: "shared internal token required"})
  end

  def select_password(conn, params) do
    case SelectPassword.deliver(params["password"]) do
      {:ok, result} ->
        Logger.info("VictoriaLogs select password delivered: #{result}")
        json(conn, %{result: result})

      {:error, :empty} ->
        conn |> put_status(:bad_request) |> json(%{error: "password is required"})

      {:error, :rejected_by_store} ->
        Logger.warning("VictoriaLogs select password refused: the store rejected it")
        conn |> put_status(:unprocessable_entity) |> json(%{error: "rejected_by_store"})

      {:error, {:store_unavailable, reason}} ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{error: "store_unavailable", detail: inspect(reason)})

      {:error, {:bound_elsewhere, target}} ->
        conn
        |> put_status(:conflict)
        |> json(%{error: "VICTORIALOGS_SELECT_PASSWORD is bound to #{target}; not changed"})

      {:error, _other} ->
        conn
        |> put_status(:internal_server_error)
        |> json(%{error: "could not store the password"})
    end
  end
end
