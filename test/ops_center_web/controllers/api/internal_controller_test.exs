defmodule OpsCenterWeb.Api.InternalControllerTest do
  use OpsCenterWeb.ConnCase, async: false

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

    project = Factory.create!(:project, %{slug: "np-#{System.unique_integer([:positive])}"})

    server =
      Factory.create!(:server, %{
        name: "np-srv-#{System.unique_integer([:positive])}"
      })

    %{project: project, server: server}
  end

  defp authed(conn) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("content-type", "application/json")
  end

  describe "GET /api/internal/network-pools/:project_slug/:server_name" do
    test "returns pool when it exists", %{conn: conn, project: project, server: server} do
      pool =
        Factory.create!(:server_network_pool, %{
          project_id: project.id,
          server_id: server.id,
          base_ip: "172.20.1.16",
          prefix_len: 29,
          pool_size: 6
        })

      conn =
        conn
        |> authed()
        |> get("/api/internal/network-pools/#{project.slug}/#{server.name}")

      assert json_response(conn, 200) == %{
               "base_ip" => pool.base_ip,
               "prefix_len" => pool.prefix_len,
               "pool_size" => pool.pool_size
             }
    end

    test "returns 404 when pool does not exist", %{conn: conn, project: project, server: server} do
      conn =
        conn
        |> authed()
        |> get("/api/internal/network-pools/#{project.slug}/#{server.name}")

      assert json_response(conn, 404) == %{"error" => "pool_not_found"}
    end

    test "returns 404 for unknown project", %{conn: conn, server: server} do
      conn =
        conn
        |> authed()
        |> get("/api/internal/network-pools/unknown-project/#{server.name}")

      assert json_response(conn, 404) == %{"error" => "pool_not_found"}
    end

    test "returns 404 for unknown server", %{conn: conn, project: project} do
      conn =
        conn
        |> authed()
        |> get("/api/internal/network-pools/#{project.slug}/unknown-server")

      assert json_response(conn, 404) == %{"error" => "pool_not_found"}
    end

    test "rejects requests without bearer token", %{conn: conn, project: project, server: server} do
      conn = get(conn, "/api/internal/network-pools/#{project.slug}/#{server.name}")
      assert json_response(conn, 401)
    end
  end

  describe "POST /api/internal/telemetry" do
    test "accepts a single fusebox event", %{conn: conn} do
      payload = %{
        event_name: ["fusebox", "vm", "start"],
        measurements: %{duration_ms: 3000},
        metadata: %{project_slug: "test_proj", outcome: "ok"}
      }

      conn =
        conn
        |> authed()
        |> post("/api/internal/telemetry", Jason.encode!(payload))

      assert json_response(conn, 200)["status"] == "ok"
    end

    test "accepts a batch of events from TelemetryForwarder", %{conn: conn} do
      payload = %{
        events: [
          %{
            event_name: ["fusebox", "vm", "start"],
            measurements: %{duration_ms: 3000},
            metadata: %{project_slug: "test_proj", outcome: "ok"}
          },
          %{
            event_name: ["fusebox", "host", "resources"],
            measurements: %{disk_free_gb: 30, vm_count: 2},
            metadata: %{server_name: "server1"}
          }
        ]
      }

      conn =
        conn
        |> authed()
        |> post("/api/internal/telemetry", Jason.encode!(payload))

      assert json_response(conn, 200)["ingested"] == 2
    end

    test "rejects events with disallowed prefix", %{conn: conn} do
      payload = %{
        event_name: ["kernel", "exec", "arbitrary"],
        measurements: %{},
        metadata: %{}
      }

      conn =
        conn
        |> authed()
        |> post("/api/internal/telemetry", Jason.encode!(payload))

      # Still 200 — we silently drop disallowed events rather than erroring
      assert json_response(conn, 200)
    end

    test "rejects unauthenticated requests", %{conn: conn} do
      payload = %{
        event_name: ["fusebox", "vm", "start"],
        measurements: %{},
        metadata: %{}
      }

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/api/internal/telemetry", Jason.encode!(payload))

      assert json_response(conn, 401)
    end
  end

  describe "POST /api/internal/probe-results (B-118 external prober)" do
    alias OpsCenter.Domain.PublicEndpointStatus

    test "ingests external results into telemetry + status table", %{conn: conn} do
      domain = "ext-#{System.unique_integer([:positive])}.example.com"

      payload = %{
        results: [
          %{
            domain: domain,
            project_slug: "blog",
            outcome: "ok",
            status_code: 200,
            latency_ms: 42,
            probed_at: DateTime.to_iso8601(DateTime.utc_now())
          }
        ]
      }

      conn =
        conn
        |> authed()
        |> post("/api/internal/probe-results", Jason.encode!(payload))

      assert json_response(conn, 200) == %{"status" => "ok", "ingested" => 1}

      assert {:ok, [row | _]} =
               PublicEndpointStatus.latest_external_for_domain(domain, authorize?: false)

      assert row.vantage == :external
      assert row.outcome == :ok
      assert row.status_code == 200
    end

    test "rejects payload without a results array", %{conn: conn} do
      conn =
        conn
        |> authed()
        |> post("/api/internal/probe-results", Jason.encode!(%{nope: true}))

      assert json_response(conn, 400)
    end

    test "requires the internal token", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/api/internal/probe-results", Jason.encode!(%{results: []}))

      assert json_response(conn, 401)
    end
  end
end
