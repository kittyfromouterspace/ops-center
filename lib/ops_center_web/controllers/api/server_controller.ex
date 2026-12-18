defmodule OpsCenterWeb.Api.ServerController do
  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.Server

  require Logger

  def drain(conn, %{"id" => server_id}) do
    user = conn.assigns.current_user

    # Server operations are admin-only (the resource policy enforces the same;
    # B-1458/API-01: the guard previously admitted :user, and the call passed
    # a map into a positional-arg interface, so the route never worked).
    if user.platform_role == :admin do
      case Server.drain(server_id, actor: user) do
        {:ok, result} ->
          json(conn, %{status: "draining", message: result})

        {:error, reason} ->
          Logger.error("Server drain failed for #{server_id}: #{inspect(reason)}")

          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "Failed to drain server"})
      end
    else
      conn |> put_status(:forbidden) |> json(%{error: "Admin access required"})
    end
  end

  def bring_online(conn, %{"id" => server_id}) do
    user = conn.assigns.current_user

    if user.platform_role == :admin do
      case Server.bring_online(server_id, actor: user) do
        {:ok, result} ->
          json(conn, %{status: "online", message: result})

        {:error, reason} ->
          Logger.error("Server bring-online failed for #{server_id}: #{inspect(reason)}")

          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "Failed to bring server online"})
      end
    else
      conn |> put_status(:forbidden) |> json(%{error: "Admin access required"})
    end
  end
end
