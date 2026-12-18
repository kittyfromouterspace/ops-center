defmodule OpsCenterWeb.Api.V1.DriftController do
  @moduledoc """
  `GET /api/v1/drift` — the canonical drift view for the mobile client.

  A flat projection (one row per project/server), so it ships as a plain JSON
  array rather than a JSON:API resource collection — it has no real identity,
  it's a computed view (B-158 transport-by-shape). Derivation is shared with
  `/drift` via `OpsCenter.Drift` (manifest §1.6), actor-scoped through the
  authenticated `current_user`.
  """
  use OpsCenterWeb, :controller

  alias OpsCenterWeb.Api.V1.Serializer

  def index(conn, _params) do
    rows = OpsCenter.Drift.rows(conn.assigns.current_user)
    json(conn, %{data: Enum.map(rows, &Serializer.drift_row/1)})
  end
end
