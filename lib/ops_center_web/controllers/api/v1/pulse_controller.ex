defmodule OpsCenterWeb.Api.V1.PulseController do
  @moduledoc """
  B-2319: one round trip for the phone's Pulse verdict screen — the merged
  fleet + agent digest.

    * `infra` — ops_center-native counts from the Mission Control dashboard
      (alert tone/count, drift, down, paused), computed in-process.
    * `forge` — the coding-agent aggregate (queue, running runs, today's
      outcomes + spend + quota, team availability, 24h feed), proxied with
      the caller's own forwarded credential, best-effort: the forge being
      down sets `forge_available: false` and nulls the section — the
      verdict degrades, it never disappears.

  Admin-only (spend + operations data).
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Integrations.CodingAgent, as: Client
  alias OpsCenter.MissionControl
  alias OpsCenter.PulseVerdict
  alias OpsCenterWeb.Api.V1.Serializer

  def index(conn, _params) do
    admin_conn(conn, fn ->
      user = conn.assigns.current_user
      mc = Serializer.mission_control(MissionControl.dashboard(user))
      now = mc[:now] || %{}

      forge_result = Client.pulse(authorization(conn))
      {forge_available, forge} = forge_section(forge_result)

      infra = %{
        "alert_tone" => now[:alert_tone],
        "active_alerts" => now[:alert_count],
        "drift" => length(now[:drift] || []),
        "down" => length(now[:down] || []),
        "paused" => length(now[:paused] || [])
      }

      json(conn, %{
        "verdict" => PulseVerdict.compose(infra, forge, forge_available),
        "forge_available" => forge_available,
        "forge" => forge,
        "infra" => infra
      })
    end)
  end

  defp forge_section({:ok, payload}), do: {true, payload}
  defp forge_section({:error, _}), do: {false, nil}

  # Admin-only gate for every approvals operation.
  defp admin_conn(conn, block) do
    if conn.assigns.current_user.platform_role == :admin do
      block.()
    else
      conn
      |> put_status(:forbidden)
      |> json(%{"error" => "the pulse is admin-only"})
    end
  end

  defp authorization(conn) do
    case get_req_header(conn, "authorization") do
      [value | _] -> value
      [] -> nil
    end
  end
end
