defmodule OpsCenterWeb.EndpointIngressTest do
  @moduledoc """
  B-1314: the mount-point test that 2026-08-30 was missing.

  `OpsCenterWeb.Endpoint` runs an ordered plug pipeline BEFORE the router, so
  any endpoint plug that halts halts every path — the UI, `/mcp`, the OAuth
  callbacks, all of `/api/internal/*` and `/api/webhooks/github`. On
  2026-08-30 `InternalOnly` was mounted there without a `request_path` check
  and 404'd the entire site to the internet for ~50 minutes. The whole suite
  (2238 tests) stayed green, because the only test touching the plug called
  `call/2` directly with a hardcoded `/metrics` URL — it pinned the IP
  predicate and never the mount point.

  These tests dispatch through the real endpoint, so they fail if a future
  endpoint-level plug over-reaches. They deliberately assert "not 404" rather
  than an exact status: what matters is that the route is REACHABLE. Auth
  answers (401/302) are the route working.

  The blast radius is the point. `/api/webhooks/github` is the deploy trigger
  and `/api/internal/build-queue/claim` is how the builder gets work — losing
  those means losing the ability to ship the fix for whatever broke them.
  """
  use OpsCenterWeb.ConnCase, async: false

  # Not RFC1918, and outside the ranges RemoteIp treats as reserved.
  @public_ip "8.8.8.8"

  # Reached over the mesh/fc-bridge in production, so they must survive the
  # guard — but they are also reached from OUTSIDE it (server6/7 have no local
  # ops_center VM; the build agent egresses through server6's proxy, B-278),
  # which is exactly why a public source must not get a 404 here.
  @control_plane [
    {:get, "/"},
    {:get, "/sign-in"},
    {:get, "/mcp"},
    {:post, "/api/webhooks/github"},
    {:post, "/api/internal/heartbeat"},
    {:post, "/api/internal/build-queue/claim"},
    {:post, "/api/internal/telemetry"},
    {:post, "/api/internal/probe-results"}
  ]

  defp from_public(conn), do: put_req_header(conn, "x-forwarded-for", @public_ip)

  defp dispatch(conn, :get, path), do: get(conn, path)
  defp dispatch(conn, :post, path), do: post(conn, path, %{})

  describe "control-plane ingress, from a public source" do
    test "no endpoint plug 404s a control-plane path", %{conn: conn} do
      for {verb, path} <- @control_plane do
        resp = conn |> from_public() |> dispatch(verb, path)

        refute resp.status == 404,
               "#{verb |> to_string() |> String.upcase()} #{path} returned 404 for a public " <>
                 "source — an endpoint plug is halting more than it should (B-1314). " <>
                 "Auth failures are fine here; 404 means the route was never reached."
      end
    end

    test "a spoofed private x-forwarded-for cannot be the reason it works", %{conn: conn} do
      # Guards against a test that only passes because the source looked
      # internal. HAProxy appends the real client rightmost, so the rightmost
      # entry is what RemoteIp honours.
      resp =
        conn
        |> put_req_header("x-forwarded-for", "10.0.0.5, #{@public_ip}")
        |> get("/")

      refute resp.status == 404
    end
  end

  # cf9d3b1e kept /metrics mesh-only. B-3251 (2026-11-29) went further: no
  # metrics are served at all — apps PUSH them over their capability grant
  # (MetricsIngestController), so an internal source no longer gets them
  # either. The public 404 is the original goal and still holds.
  describe "/metrics is not served (B-3251; was mesh-only since cf9d3b1e)" do
    test "404s for a public source", %{conn: conn} do
      resp = conn |> from_public() |> get("/metrics")
      assert resp.status == 404
    end

    test "is not served to an RFC1918 source either — metrics are pushed, never pulled", %{
      conn: conn
    } do
      resp =
        conn
        |> put_req_header("x-forwarded-for", "172.20.4.1")
        |> get("/metrics")

      assert resp.status == 404
      refute resp.resp_body =~ "beam_vm"
    end
  end

  describe "/health stays public" do
    test "answers a public source", %{conn: conn} do
      resp = conn |> from_public() |> get("/health")
      refute resp.status == 404
    end
  end
end
