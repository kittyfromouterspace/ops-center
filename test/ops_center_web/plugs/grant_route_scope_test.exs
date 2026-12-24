defmodule OpsCenterWeb.Plugs.GrantRouteScopeTest do
  @moduledoc """
  B-3266: a capability grant is only good on the routes made for it. Before
  this, a tenant's runtime_heartbeat grant was accepted like the shared bearer
  on every /api/internal route whose controller did not check it.
  """
  use OpsCenterWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.Factory
  alias OpsCenterWeb.Plugs.GrantRouteScope

  @token "test-internal-token"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @token)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :internal_api_token, prev),
        else: Application.delete_env(:ops_center, :internal_api_token)
    end)

    :ok
  end

  defp heartbeat_grant(slug) do
    {:ok, _grant, token} =
      CapabilityGrants.issue(:runtime_heartbeat,
        subject: "#{slug}@server4",
        slug: slug,
        server_name: "server4",
        capabilities: [:heartbeat_write]
      )

    token
  end

  defp build_grant do
    {:ok, _grant, token} =
      CapabilityGrants.issue(:build_worker,
        subject: "build_agent/build_worker",
        slug: "build_agent",
        capabilities: [:build_write]
      )

    token
  end

  defp bearer(conn, token) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
  end

  defp refused_by_scope?(conn), do: conn.status == 403 and conn.resp_body =~ "grant_not_allowed"

  test "a tenant grant is refused on a host route, logged without token material", %{conn: conn} do
    token = heartbeat_grant("blog")

    log =
      capture_log(fn ->
        resp =
          conn |> bearer(token) |> post("/api/internal/host_facts", %{"server_name" => "server4"})

        # B-39: host routes take host grants only; a tenant's is the wrong type.
        assert %{"error" => "grant_not_allowed", "reason" => "grant_type_not_allowed"} =
                 json_response(resp, 403)
      end)

    assert log =~ "subject=blog@server4"
    assert log =~ "HostFactsController.host_facts"
    refute log =~ token
  end

  test "deploy callbacks take the build worker's grant, never a tenant's", %{conn: conn} do
    id = Ecto.UUID.generate()
    body = %{"status" => "running"}

    capture_log(fn ->
      assert refused_by_scope?(
               conn
               |> bearer(heartbeat_grant("blog"))
               |> post("/api/internal/deployments/#{id}/status", body)
             )
    end)

    refute refused_by_scope?(
             build_conn()
             |> bearer(build_grant())
             |> post("/api/internal/deployments/#{id}/status", body)
           )
  end

  test "a project reads only its own fleet intent", %{conn: conn} do
    token = heartbeat_grant("blog")

    capture_log(fn ->
      resp = conn |> bearer(token) |> get("/api/internal/fleet/app_a")
      assert %{"reason" => "project_mismatch"} = json_response(resp, 403)
    end)

    refute refused_by_scope?(build_conn() |> bearer(token) |> get("/api/internal/fleet/blog"))
  end

  test "a project reports only its own project nodes", %{conn: conn} do
    token = heartbeat_grant("app_a")
    body = %{"node" => "vm-scope-test", "status" => %{}}

    capture_log(fn ->
      resp =
        conn
        |> bearer(token)
        |> post("/api/internal/project_node_status", Map.put(body, "project_slug", "blog"))

      assert %{"reason" => "project_mismatch"} = json_response(resp, 403)
    end)

    resp =
      build_conn()
      |> bearer(token)
      |> post("/api/internal/project_node_status", Map.put(body, "project_slug", "app_a"))

    assert %{"status" => "ok"} = json_response(resp, 200)
  end

  test "routes whose controller scopes the grant itself still see it", %{conn: conn} do
    # The heartbeat controller's own subject binding answers, not this plug.
    resp =
      conn
      |> bearer(heartbeat_grant("blog"))
      |> post("/api/internal/heartbeat", %{"project_slug" => "blog", "server_name" => "server4"})

    refute refused_by_scope?(resp)
  end

  test "the shared bearer carries no grant and is untouched", %{conn: conn} do
    resp = conn |> bearer(@token) |> get("/api/internal/fleet/app_a")
    refute refused_by_scope?(resp)
  end

  # Every /api/internal route on the grant-accepting pipeline has a deliberate
  # decision. A new route lands as :deny (shared bearer only) and this table
  # must be updated to open it to a grant.
  @expected %{
    "POST /api/internal/heartbeat" => :self_checked,
    "POST /api/internal/metrics" => :self_checked,
    "POST /api/internal/analytics" => :self_checked,
    "POST /api/internal/crons/:cron/checkin" => :self_checked,
    "GET /api/internal/projects/:project_slug/domains" => :self_checked,
    "POST /api/internal/projects/:project_slug/domains" => :self_checked,
    "DELETE /api/internal/projects/:project_slug/domains/:domain" => :self_checked,
    "POST /api/internal/step_timings" => :self_checked,
    "GET /api/internal/step_timings/:project/:kind" => :self_checked,
    "POST /api/internal/ssh-cert" => :self_checked,
    "POST /api/internal/github-token" => :self_checked,
    # B-19: the controller accepts only a :dev_secrets_reader grant.
    "POST /api/internal/dev-secrets/:slug" => :self_checked,
    "POST /api/internal/build-queue/claim" => :self_checked,
    "POST /api/internal/build-queue/:id/done" => :self_checked,
    "POST /api/internal/build-queue/:id/failed" => :self_checked,
    "POST /api/internal/build-queue/:id/step" => :self_checked,
    "POST /api/internal/build-queue/:id/log" => :self_checked,
    "POST /api/internal/build-queue/:id/dependency-manifest" => :self_checked,
    "POST /api/internal/artifacts" => :self_checked,
    "POST /api/internal/artifacts/:hash/status" => :self_checked,
    "POST /api/internal/artifacts/:hash/present_on" => :self_checked,
    "POST /api/internal/deployments/:id/log" => {:grant_types, [:build_worker, :host_observation]},
    "POST /api/internal/deployments/:id/status" => {:grant_types, [:build_worker, :host_observation]},
    "POST /api/internal/deployments/:id/telemetry" => {:grant_types, [:build_worker, :host_observation]},
    "GET /api/internal/fleet/:slug" => {:runtime_project, "slug"},
    # B-39: host grants, bound to their own server where the route names one.
    "POST /api/internal/host_facts" => {:host_server, "server_name"},
    "GET /api/internal/watched_units/:server_name" => {:host_server, "server_name"},
    "GET /api/internal/network-pools/:project_slug/:server_name" => {:host_server, "server_name"},
    "POST /api/internal/artifacts/inventory" => {:host_server, "host"},
    "POST /api/internal/security/events" => {:grant_types, [:host_observation]},
    "POST /api/internal/probe-results" => {:grant_types, [:host_observation]},
    "POST /api/internal/telemetry" => {:grant_types, [:host_observation]},
    "GET /api/internal/host-admins" => {:grant_types, [:host_observation]},
    "POST /api/internal/backup_status" => {:grant_types, [:host_observation]},
    "POST /api/internal/project_node_status" => {:runtime_project, "project_slug"}
  }

  test "every internal route's grant policy is a deliberate decision" do
    routes =
      for r <- Phoenix.Router.routes(OpsCenterWeb.Router),
          String.starts_with?(r.path, "/api/internal/"),
          r.plug != OpsCenterWeb.Api.SecretsBundleController,
          do: {"#{r.verb |> to_string() |> String.upcase()} #{r.path}", GrantRouteScope.policy({r.plug, r.plug_opts})}

    actual = Map.new(routes)

    for {route, policy} <- @expected do
      assert Map.get(actual, route) == policy,
             "#{route}: expected #{inspect(policy)}, got #{inspect(Map.get(actual, route))}"
    end

    for {route, policy} <- actual, not Map.has_key?(@expected, route) do
      assert policy == :deny,
             "#{route} is open to grants (#{inspect(policy)}) but not in the expected table"
    end

    # The shared-bearer-only routes really are refused, not merely unlisted.
    assert actual["POST /api/internal/victorialogs/select-password"] == :deny
  end

  describe "B-39: host grants" do
    defp host_grant(server) do
      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      Factory.create!(:server, %{name: server})

      {:ok, _} =
        CapabilityGrants.register_host_observation(server, CapabilityGrants.hash_token(token))

      token
    end

    test "host routes take the host's own grant, for its own server only", %{conn: conn} do
      token = host_grant("server4")
      Factory.create!(:server, %{name: "server5"})

      own =
        build_conn()
        |> bearer(token)
        |> post("/api/internal/host_facts", %{"server_name" => "server4"})

      refute refused_by_scope?(own)

      log =
        capture_log(fn ->
          other =
            conn
            |> bearer(token)
            |> post("/api/internal/host_facts", %{"server_name" => "server5"})

          assert %{"reason" => "server_mismatch"} = json_response(other, 403)
        end)

      assert log =~ "subject=host:server4"
      refute log =~ token

      refute refused_by_scope?(
               build_conn()
               |> bearer(token)
               |> get("/api/internal/watched_units/server4")
             )

      assert refused_by_scope?(
               build_conn()
               |> bearer(token)
               |> get("/api/internal/watched_units/server5")
             )

      inv = %{"host" => "server4", "artifacts" => []}

      refute refused_by_scope?(
               build_conn()
               |> bearer(token)
               |> post("/api/internal/artifacts/inventory", inv)
             )

      inv5 = %{"host" => "server5", "artifacts" => []}

      assert refused_by_scope?(
               build_conn()
               |> bearer(token)
               |> post("/api/internal/artifacts/inventory", inv5)
             )
    end

    test "fleet-wide host reports take any host grant", %{conn: conn} do
      token = host_grant("server6")

      resp = conn |> bearer(token) |> post("/api/internal/security/events", %{"events" => []})
      refute refused_by_scope?(resp)

      resp =
        build_conn() |> bearer(token) |> post("/api/internal/probe-results", %{"results" => []})

      refute refused_by_scope?(resp)
    end

    test "deploy callbacks take a host grant too", %{conn: conn} do
      token = host_grant("server7")
      id = Ecto.UUID.generate()

      resp =
        conn |> bearer(token) |> post("/api/internal/deployments/#{id}/log", %{"line" => "x"})

      refute refused_by_scope?(resp)
    end

    test "operator lookups stay closed to host grants", %{conn: conn} do
      token = host_grant("server8")
      resp = conn |> bearer(token) |> post("/api/internal/victorialogs/select-password", %{})
      assert refused_by_scope?(resp)
    end
  end
end
