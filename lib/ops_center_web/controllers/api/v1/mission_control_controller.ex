defmodule OpsCenterWeb.Api.V1.MissionControlController do
  @moduledoc """
  `GET /api/v1/mission-control` — the NOW / SOON / ROLL-UP dashboard.

  A nested composite aggregate (bands → row lists → nested records + counts),
  so it ships as a bespoke JSON object via a plain controller rather than being
  forced into JSON:API's resource/relationship envelope (B-158
  transport-by-shape). Derivation is shared with `MissionControlLive` via
  `OpsCenter.MissionControl` (manifest §1.6), actor-scoped through the
  authenticated `current_user`.
  """
  use OpsCenterWeb, :controller

  alias OpsCenterWeb.Api.V1.Serializer

  def index(conn, _params) do
    dashboard = OpsCenter.MissionControl.dashboard(conn.assigns.current_user)
    json(conn, Serializer.mission_control(dashboard))
  end
end
