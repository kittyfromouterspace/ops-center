defmodule OpsCenterWeb.Api.V1.Watch.PairingController do
  @moduledoc """
  B-3014/B-3025: anonymous half of watch pairing.

    * `POST /api/v1/watch/pair/start` — mint a code and a private poll token.
    * `POST /api/v1/watch/pair/poll` — long-poll by the watch. The approved
      response carries the one-time device token.

  Both routes are rate-limited by IP and expire in five minutes. The poll
  token is the only secret the watch keeps until it is paired; the code is
  safe to show on screen.

  B-3025: a poll on a pending pairing now parks until the pairing changes or
  `watch_pairing_poll_hold_ms` elapses, then re-reads the DB before answering.
  Concurrent held polls are bounded per client IP.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Watch
  alias OpsCenter.Watch.PairingPollRegistry

  require Logger

  @default_hold_ms 20_000

  def start(conn, _params) do
    case Watch.start_pairing() do
      {:ok, pairing} ->
        json(conn, %{
          "code" => pairing.code,
          "poll_token" => pairing.poll_token,
          "expires_at" => DateTime.to_iso8601(pairing.expires_at),
          "expires_in_seconds" => pairing.expires_in_seconds,
          "verification_uri" => pairing.verification_uri,
          "qr_payload" => pairing.qr_payload
        })

      {:error, error} ->
        Logger.error("watch pairing start failed: #{inspect(error)}")

        conn
        |> put_status(:internal_server_error)
        |> json(%{"error" => "could not start pairing"})
    end
  end

  def poll(conn, %{"poll_token" => poll_token}) when is_binary(poll_token) and poll_token != "" do
    case Watch.poll_pairing(poll_token) do
      {:ok, %{status: :pending, pairing_id: pairing_id} = result} when is_binary(pairing_id) ->
        maybe_hold(conn, poll_token, pairing_id, result)

      result ->
        render_poll(conn, result)
    end
  end

  def poll(conn, _params) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{"error" => "poll_token is required"})
  end

  defp maybe_hold(conn, poll_token, pairing_id, result) do
    hold_ms = hold_ms()

    if hold_ms > 0 do
      ip = ip_key(conn)

      case PairingPollRegistry.acquire(ip) do
        :ok ->
          try do
            hold(conn, poll_token, pairing_id, hold_ms)
          after
            PairingPollRegistry.release(ip)
          end

        :over_cap ->
          # Past the cap: answer straight away, as before B-3025.
          render_poll(conn, {:ok, result})
      end
    else
      render_poll(conn, {:ok, result})
    end
  end

  defp hold(conn, poll_token, pairing_id, hold_ms) do
    topic = "watch_pairing:#{pairing_id}"
    :ok = Phoenix.PubSub.subscribe(OpsCenter.PubSub, topic)

    try do
      # Re-read straight after subscribing so an approval that landed during
      # the first-read/subscribe window is not lost until the hold timeout.
      result =
        case Watch.poll_pairing(poll_token) do
          {:ok, %{status: :pending}} ->
            receive do
              {:pairing_changed, ^pairing_id} -> :changed
            after
              hold_ms -> :timeout
            end

            # Never trust the wake-up on its own: another node may have
            # approved, expired or already consumed the pairing. Always
            # re-read the DB and answer from that.
            Watch.poll_pairing(poll_token)

          other ->
            other
        end

      render_poll(conn, result)
    after
      Phoenix.PubSub.unsubscribe(OpsCenter.PubSub, topic)
    end
  end

  defp render_poll(conn, {:ok, %{status: :approved} = result}) do
    json(conn, %{
      "status" => "approved",
      "token" => result.token,
      "device_id" => result.device_id,
      "expires_at" => iso(result.expires_at)
    })
  end

  defp render_poll(conn, {:ok, %{status: :pending}}) do
    json(conn, %{"status" => "pending", "retry_after_ms" => 0})
  end

  defp render_poll(conn, {:ok, %{status: status}}) do
    json(conn, %{"status" => to_string(status)})
  end

  defp render_poll(conn, {:error, _}) do
    conn
    |> put_status(:internal_server_error)
    |> json(%{"error" => "could not poll pairing"})
  end

  # Read at request time so tests (and runtime config) can tune the hold
  # without restarting the supervision tree.
  defp hold_ms do
    case Application.get_env(:ops_center, :watch_pairing_poll_hold_ms, @default_hold_ms) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> @default_hold_ms
    end
  end

  defp ip_key(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
end
