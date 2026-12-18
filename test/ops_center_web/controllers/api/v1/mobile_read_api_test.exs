defmodule OpsCenterWeb.Api.V1.MobileReadApiTest do
  @moduledoc """
  Mobile read API (B-158): auth gating + wire-shape contract for the composite
  `/api/v1/drift` and `/api/v1/mission-control` endpoints.
  """
  use OpsCenterWeb.ConnCase

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory

  defp admin_key_conn(conn) do
    admin = Factory.create!(:admin)
    key = ApiKey.create!(admin.id, %{label: "test"}, authorize?: false)
    plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)

    {put_req_header(conn, "authorization", "Bearer #{plaintext}"), admin}
  end

  # JSON:API requests negotiate the application/vnd.api+json media type.
  defp json_api_get(conn, path) do
    conn
    |> put_req_header("accept", "application/vnd.api+json")
    |> get(path)
  end

  describe "GET /api/v1/drift" do
    test "401 without a bearer token", %{conn: conn} do
      conn = get(conn, ~p"/api/v1/drift")
      assert json_response(conn, 401)
    end

    test "200 with an admin API key, returns a data array", %{conn: conn} do
      {conn, _admin} = admin_key_conn(conn)
      conn = get(conn, ~p"/api/v1/drift")

      assert %{"data" => rows} = json_response(conn, 200)
      assert is_list(rows)
    end

    test "serializes a seeded intent into the prototype DriftRow shape", %{conn: conn} do
      project = Factory.create!(:project, slug: "mobiletest")

      ProjectIntent
      |> Ash.Changeset.for_create(
        :create,
        %{project_id: project.id, replica_servers: ["server1"], desired_version: "abc123"},
        authorize?: false
      )
      |> Ash.create!()

      {conn, _admin} = admin_key_conn(conn)
      %{"data" => rows} = json_response(get(conn, ~p"/api/v1/drift"), 200)

      row = Enum.find(rows, &(&1["project_slug"] == "mobiletest"))
      assert row, "expected a drift row for the seeded project"

      # No replica was posted → an unpaused intent reads as missing drift.
      assert row["server_name"] == "server1"
      assert row["desired_version"] == "abc123"
      assert row["health"] == "missing"
      assert row["paused"] == false
      # Wire-shape transforms: github_drift? → github_drift (boolean), and a
      # nil resource_health serializes to JSON null (not a tuple).
      assert row["github_drift"] == false
      assert is_nil(row["resource_health"])
      # swap_phase defaults to "idle" when no open SwapAttempt exists.
      assert row["swap_phase"] == "idle"
    end
  end

  describe "GET /api/v1/mission-control" do
    test "401 without a bearer token", %{conn: conn} do
      conn = get(conn, ~p"/api/v1/mission-control")
      assert json_response(conn, 401)
    end

    test "200 returns the NOW/SOON band aggregate", %{conn: conn} do
      {conn, _admin} = admin_key_conn(conn)
      body = json_response(get(conn, ~p"/api/v1/mission-control"), 200)

      assert is_list(body["projects"])
      assert is_list(body["rows"])
      assert is_integer(body["total_replicas"])
      assert %{"drift" => _, "down" => _, "alerts" => _, "alert_count" => _} = body["now"]
      assert %{"queue_depth" => _, "capacity_pressure" => _} = body["soon"]
    end
  end

  describe "JSON:API resources (Alert, Incident)" do
    test "GET /api/v1/alerts requires auth", %{conn: conn} do
      conn = json_api_get(conn, "/api/v1/alerts")
      assert conn.status == 401
    end

    test "GET /api/v1/alerts returns active alerts as a JSON:API document", %{conn: conn} do
      Alert
      |> Ash.Changeset.for_create(
        :create,
        %{
          service_name: "mobile-test-svc",
          alert_type: :reconciler_silent,
          severity: :warning,
          status: :active,
          message: "boom"
        },
        authorize?: false
      )
      |> Ash.create!()

      {conn, _admin} = admin_key_conn(conn)
      conn = json_api_get(conn, "/api/v1/alerts")

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert is_list(body["data"])
      alert = Enum.find(body["data"], &(&1["attributes"]["service_name"] == "mobile-test-svc"))
      assert alert["type"] == "alert"
      assert alert["attributes"]["severity"] == "warning"
    end

    test "GET /api/v1/incidents returns a JSON:API document", %{conn: conn} do
      {conn, _admin} = admin_key_conn(conn)
      conn = json_api_get(conn, "/api/v1/incidents")

      assert conn.status == 200
      assert %{"data" => data} = Jason.decode!(conn.resp_body)
      assert is_list(data)
    end
  end

  describe "OpenAPI spec" do
    test "GET /api/v1/open_api serves the spec for client type generation", %{conn: conn} do
      {conn, _admin} = admin_key_conn(conn)
      conn = get(conn, "/api/v1/open_api")

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert is_binary(body["openapi"])
      assert Enum.any?(Map.keys(body["paths"] || %{}), &String.contains?(&1, "alerts"))
    end
  end
end
