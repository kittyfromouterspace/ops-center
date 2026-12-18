defmodule OpsCenterWeb.Api.V1.WatchDevicesController do
  @moduledoc """
  B-3014: the phone's half of watch pairing.

    * `GET /api/v1/watch-devices` — the caller's paired watches.
    * `POST /api/v1/watch-devices/pair` — approve a code shown on a watch.
    * `DELETE /api/v1/watch-devices/:id` — revoke a watch (soft delete).

  Admin-only for pairing, because every approval action is admin-only today.
  Listing and revoking are self-scoped like `/push-devices`; someone else's id
  reads as 404, never 403, so device ids stay unenumerable.
  """
  use OpsCenterWeb, :controller

  alias Ash.Error.Invalid
  alias Ash.Error.Query.NotFound
  alias OpsCenter.Domain.WatchDevice
  alias OpsCenter.Watch

  require Ash.Query
  require Logger

  def index(conn, _params) do
    user = conn.assigns.current_user

    case WatchDevice
         |> Ash.Query.filter(user_id == ^user.id)
         |> Ash.Query.sort(inserted_at: :desc)
         |> Ash.read(actor: user) do
      {:ok, devices} ->
        json(conn, %{"data" => Enum.map(devices, &device_body/1)})

      {:error, error} ->
        render_error(conn, error)
    end
  end

  def pair(conn, %{"code" => code} = params) when is_binary(code) and code != "" do
    admin_conn(conn, fn ->
      user = conn.assigns.current_user

      case Watch.approve_pairing(code, user, params["label"]) do
        {:ok, device} ->
          json(conn, device_body(device))

        {:error, :not_found} ->
          conn
          |> put_status(:not_found)
          |> json(%{"error" => "pairing code is invalid, expired, or already used"})

        {:error, error} ->
          Logger.warning("watch pairing approve failed: #{inspect(error)}")

          conn
          |> put_status(:unprocessable_entity)
          |> json(%{"error" => "could not pair the watch"})
      end
    end)
  end

  def pair(conn, _params) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{"error" => "code is required"})
  end

  def delete(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    with {:ok, device} <- Ash.get(WatchDevice, id, actor: user),
         {:ok, _revoked} <- WatchDevice.revoke(device, %{}, actor: user) do
      send_resp(conn, :no_content, "")
    else
      {:error, error} -> render_error(conn, error)
    end
  end

  defp admin_conn(conn, block) do
    if conn.assigns.current_user.platform_role == :admin do
      block.()
    else
      conn
      |> put_status(:forbidden)
      |> json(%{"error" => "pairing a watch is admin-only"})
    end
  end

  defp device_body(device) do
    %{
      "id" => device.id,
      "label" => device.label,
      "token_prefix" => device.token_prefix,
      "created_at" => iso(device.inserted_at),
      "last_seen_at" => iso(device.last_seen_at),
      "expires_at" => iso(device.expires_at),
      "revoked_at" => iso(device.revoked_at),
      "status" => status(device)
    }
  end

  defp status(%{revoked_at: %DateTime{}}), do: "revoked"

  defp status(%{expires_at: expires_at}) do
    if DateTime.after?(expires_at, DateTime.utc_now()), do: "active", else: "expired"
  end

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp render_error(conn, %Ash.Error.Forbidden{}) do
    conn |> put_status(:forbidden) |> json(%{"error" => "not authorized"})
  end

  defp render_error(conn, %NotFound{}) do
    conn |> put_status(:not_found) |> json(%{"error" => "watch not found"})
  end

  defp render_error(conn, %Invalid{errors: [%NotFound{} | _]}) do
    conn |> put_status(:not_found) |> json(%{"error" => "watch not found"})
  end

  defp render_error(conn, %Invalid{errors: [%Ash.Error.Invalid.InvalidPrimaryKey{} | _]}) do
    conn |> put_status(:not_found) |> json(%{"error" => "watch not found"})
  end

  defp render_error(conn, error) do
    Logger.warning("watch device op failed: #{Exception.format(:error, error)}")

    conn
    |> put_status(:unprocessable_entity)
    |> json(%{"error" => "failed to update watch devices"})
  end
end
