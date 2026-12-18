defmodule OpsCenterWeb.Api.SecretsBundleController do
  @moduledoc """
  Boot-time secret bundle endpoint for in-VM ops_center_runtime bootstrap.

  Auth: the boot token itself, presented as
  `Authorization: Bearer <token>`. Tokens are issued by
  `OpsCenter.ControlPlane.Secrets.issue_boot_token/4` immediately
  before the actuator instructs Fusebox to start a VM, and written by
  Fusebox to `/run/ops/boot-token` inside the rootfs.

  This endpoint must NOT sit behind `INTERNAL_API_TOKEN` — that
  shared bearer is for build-agent callbacks; the boot-token model
  is per-VM and one-shot.

  Transport: plain HTTP over fc-bridge / WireGuard mesh, never
  exposed publicly. Cloak-sealed bundle in the DB; bundle is
  decrypted only inside this controller before being returned.
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.ControlPlane.Secrets

  require Logger

  def fetch(conn, _params) do
    with {:ok, token} <- extract_token(conn),
         {:ok, bundle} <- Secrets.consume_token(token, calling_ip(conn)) do
      json(conn, %{bundle: bundle})
    else
      {:error, :missing_token} ->
        Logger.warning("SecretsBundle: missing or malformed Authorization header from #{calling_ip(conn)}")

        conn
        |> put_status(:unauthorized)
        |> json(%{error: "missing_token"})

      {:error, :not_found} ->
        Logger.warning("SecretsBundle: unknown token from #{calling_ip(conn)}")

        conn
        |> put_status(:unauthorized)
        |> json(%{error: "invalid_token"})

      {:error, :disabled} ->
        Logger.warning("SecretsBundle: disabled token from #{calling_ip(conn)}")

        conn
        |> put_status(:gone)
        |> json(%{error: "disabled"})

      {:error, :expired} ->
        Logger.warning("SecretsBundle: expired token from #{calling_ip(conn)}")

        conn
        |> put_status(:gone)
        |> json(%{error: "expired"})

      {:error, reason} ->
        Logger.error("SecretsBundle: unexpected error #{inspect(reason)} from #{calling_ip(conn)}")

        conn
        |> put_status(:internal_server_error)
        |> json(%{error: "internal"})
    end
  end

  defp extract_token(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> token] when byte_size(token) > 0 -> {:ok, token}
      _ -> {:error, :missing_token}
    end
  end

  defp calling_ip(conn) do
    case Plug.Conn.get_req_header(conn, "x-forwarded-for") do
      [chain | _] -> chain |> String.split(",") |> List.first() |> String.trim()
      _ -> conn.remote_ip |> :inet.ntoa() |> to_string()
    end
  end
end
