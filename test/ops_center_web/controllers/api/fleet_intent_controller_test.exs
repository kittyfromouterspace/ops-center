defmodule OpsCenterWeb.Api.FleetIntentControllerTest do
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Domain.Placement
  alias OpsCenter.Factory

  @token "test-internal-token"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @token)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:ops_center, :internal_api_token),
        else: Application.put_env(:ops_center, :internal_api_token, prev)
    end)

    :ok
  end

  defp authed(conn), do: put_req_header(conn, "authorization", "Bearer #{@token}")

  defp project(attrs),
    do: Factory.create!(:project, Map.merge(%{slug: "fic-#{System.unique_integer([:positive])}"}, attrs))

  defp composition do
    [
      %{"name" => "default", "role" => "web", "servers" => ["server4", "server5"]},
      %{
        "name" => "ingest",
        "role" => "ingest",
        "servers" => ["server4"],
        "sidecar_path" => "/dev/zvol/x"
      }
    ]
  end

  test "rejects without a bearer token", %{conn: conn} do
    p = project(%{composition: composition()})

    assert conn |> get("/api/internal/fleet/#{p.slug}") |> json_response(401)
  end

  test "returns the intended fleet", %{conn: conn} do
    p = project(%{composition: composition()})

    body = conn |> authed() |> get("/api/internal/fleet/#{p.slug}") |> json_response(200)

    assert body["project"] == p.slug
    assert body["expected_node_count"] == 3
    assert body["source"] == "composition"
    assert length(body["placements"]) == 3

    scratch = Map.new(body["placements"], &{"#{&1["server"]}/#{&1["name"]}", &1["scratch?"]})
    assert scratch["server4/ingest"]
    refute scratch["server4/default"]
  end

  test "surfaces materialized drift rather than folding it into the count", %{conn: conn} do
    p = project(%{composition: composition()})

    Placement.upsert!(%{project_id: p.id, server_name: "server6", name: "ghost"},
      authorize?: false
    )

    body = conn |> authed() |> get("/api/internal/fleet/#{p.slug}") |> json_response(200)

    assert body["expected_node_count"] == 3
    refute body["materialized"]["consistent?"]
    assert body["materialized"]["extra"] == ["server6/ghost"]
  end

  test "unknown project is 404, not an empty fleet", %{conn: conn} do
    body =
      conn
      |> authed()
      |> get("/api/internal/fleet/nope-#{System.unique_integer([:positive])}")
      |> json_response(404)

    assert body["error"] == "unknown_project"
  end

  test "a project ops_center has no intent for is 409, NEVER a zero count", %{conn: conn} do
    p = project(%{composition: []})

    body = conn |> authed() |> get("/api/internal/fleet/#{p.slug}") |> json_response(409)

    assert body["error"] == "no_intent"
    refute Map.has_key?(body, "expected_node_count")
  end
end
