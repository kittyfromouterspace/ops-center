defmodule OpsCenterWeb.NavController do
  @moduledoc """
  `GET /nav` (B-5063): the signed-in user's sidebar as JSON, from the same
  `OpsCenterWeb.Nav` data core's own layout renders.

  It sits on the browser pipeline: the caller is the user's own browser on
  ops center's origin (an Agents page under `/agents` fetches it with the
  session cookie the edge strips from the add-on's requests), so the
  session, the TOTP check and the user's role decide what it shows. Nothing
  is cached, and it sends no CORS headers, so other origins cannot read it.
  """
  use OpsCenterWeb, :controller

  alias OpsCenterWeb.Nav

  def show(conn, _params) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case Ash.PlugHelpers.get_actor(conn) do
      nil ->
        conn |> put_status(401) |> json(%{error: "not signed in"})

      user ->
        json(conn, user |> Nav.sections(Nav.load(user)) |> Nav.to_json())
    end
  end
end
