defmodule OpsCenterWeb.Api.FleetIntentController do
  @moduledoc """
  Serves ops_center's intended fleet for a project (B-1007).

  `GET /api/internal/fleet/:slug`. Auth is the same `INTERNAL_API_TOKEN`
  bearer every other `/api/internal` route uses — example_app already holds it
  as `HEARTBEAT_TOKEN` and already posts to this pipeline
  (`ProjectNodeStatusController`), so no new credential is minted for this.

  The consumer is a **quorum denominator**, which shapes the error contract:
  a caller that cannot get an answer must be able to tell that apart from a
  small fleet. So there is no degraded success here. Unknown project → 404,
  no statement of intent → 409, and both carry a machine-readable `error`.
  Returning `expected_node_count: 0` would be worse than returning nothing.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.ControlPlane.FleetIntent

  def show(conn, %{"slug" => slug}) do
    case FleetIntent.for_slug(slug) do
      {:ok, view} ->
        json(conn, view)

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "unknown_project", project: slug})

      {:error, :no_intent} ->
        conn |> put_status(:conflict) |> json(%{error: "no_intent", project: slug})
    end
  end
end
