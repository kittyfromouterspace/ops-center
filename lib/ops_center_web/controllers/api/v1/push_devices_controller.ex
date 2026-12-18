defmodule OpsCenterWeb.Api.V1.PushDevicesController do
  @moduledoc """
  B-160: device registration for the Expo push pipeline, on the `/api/v1`
  scope, actor = the `:api` pipeline's current user.

    * `GET /api/v1/push-devices` — the caller's own devices (self-scoped,
      like `/me`)
    * `POST /api/v1/push-devices` — register or re-register a device.
      Idempotent upsert on `expo_push_token`: repeat calls refresh the row
      (`platform`/`label`, clear a revocation, re-stamp `last_seen_at`)
      instead of erroring. A token already claimed by ANOTHER account is
      refused (422) rather than hijacked on the conflict path.
    * `DELETE /api/v1/push-devices/:id` — remove the caller's device.
      Someone else's id reads as 404 — the read policy only surfaces rows
      the caller owns, which keeps device ids unenumerable even to a member.

  Like `/me` this is transport-by-shape (B-158): plain JSON, ahead of the
  `JsonApiRouter` forward.
  """
  use OpsCenterWeb, :controller

  alias Ash.Error.Invalid
  alias Ash.Error.Query.NotFound
  alias OpsCenter.Domain.PushDevice

  require Ash.Query
  require Logger

  def index(conn, _params) do
    user = conn.assigns.current_user

    case PushDevice |> Ash.Query.filter(user_id == ^user.id) |> Ash.read(actor: user) do
      {:ok, devices} ->
        json(conn, %{"data" => Enum.map(devices, &device_body/1)})

      {:error, error} ->
        render_error(conn, error)
    end
  end

  def create(conn, %{"expo_push_token" => token} = params) when is_binary(token) and token != "" do
    user = conn.assigns.current_user

    case PushDevice.register(token, platform(params), params["label"], user.id, actor: user) do
      {:ok, device} ->
        # 200, not 201: the register is an idempotent upsert — the second
        # call for the same token is a refresh, not a fresh row.
        json(conn, device_body(device))

      {:error, error} ->
        render_error(conn, error)
    end
  end

  def create(conn, _params) do
    conn |> put_status(:unprocessable_entity) |> json(%{"error" => "expo_push_token is required"})
  end

  def delete(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    case Ash.get(PushDevice, id, actor: user) do
      {:ok, device} ->
        case Ash.destroy(device, actor: user) do
          :ok ->
            send_resp(conn, :no_content, "")

          {:ok, _} ->
            send_resp(conn, :no_content, "")

          {:error, error} ->
            render_error(conn, error)
        end

      # ── body + params ────────────────────────────────────────────────────────

      {:error, error} ->
        render_error(conn, error)
    end
  end

  defp device_body(device) do
    %{
      "id" => device.id,
      "platform" => to_string(device.platform),
      "label" => device.label,
      "expo_push_token" => device.expo_push_token,
      "last_seen_at" => iso8601(device.last_seen_at),
      "revoked_at" => iso8601(device.revoked_at)
    }
  end

  defp platform(params), do: params["platform"] || "android"

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  # Policy denials are 403; not-found (including someone else's device, via
  # the read filter) is 404; everything else — the token-claim refusal, a bad
  # platform atom, a resource validation — is 422 with the generic message;
  # details go to the log, not to the caller.
  defp render_error(conn, %Ash.Error.Forbidden{}) do
    conn |> put_status(:forbidden) |> json(%{"error" => "not authorized"})
  end

  defp render_error(conn, %NotFound{}) do
    conn
    |> put_status(:not_found)
    |> json(%{"error" => "push device not found"})
  end

  # A DELETE id that isn't even a UUID reads as not-found too — nothing at
  # that address exists for this caller (anti-enumeration stays consistent).
  defp render_error(conn, %Invalid{errors: [%Ash.Error.Invalid.InvalidPrimaryKey{} | _]}) do
    conn
    |> put_status(:not_found)
    |> json(%{"error" => "push device not found"})
  end

  defp render_error(conn, %Invalid{errors: [%NotFound{} | _]}) do
    conn
    |> put_status(:not_found)
    |> json(%{"error" => "push device not found"})
  end

  defp render_error(conn, error) do
    Logger.warning("push device op failed: #{Exception.format(:error, error)}")

    conn
    |> put_status(:unprocessable_entity)
    |> json(%{"error" => "failed to update push devices"})
  end
end
