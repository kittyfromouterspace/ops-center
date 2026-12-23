defmodule OpsCenterWeb.Api.MetricsIngestControllerTest do
  @moduledoc """
  B-3252: the private metrics channel. Real capability grants through the real
  internal-API pipeline (VerifyInternalToken) — no stubbed auth.
  """

  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.AppMetrics
  alias OpsCenter.ControlPlane.CapabilityGrants

  @path "/api/internal/metrics"
  @shared "shared-fleet-bearer-for-tests"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @shared)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :internal_api_token, prev),
        else: Application.delete_env(:ops_center, :internal_api_token)
    end)

    :ok
  end

  defp grant(slug, server, opts \\ []) do
    {:ok, _grant, token} =
      CapabilityGrants.issue(Keyword.get(opts, :type, :runtime_heartbeat),
        subject: "#{slug}@#{server}",
        slug: slug,
        server_name: server,
        placement_name: Keyword.get(opts, :placement),
        capabilities: Keyword.get(opts, :capabilities, [:heartbeat_write])
      )

    token
  end

  defp payload(metrics) do
    OpsCenter.Runtime.Metrics.build_payload(metrics, ~U[2026-11-29 13:00:00Z])
  end

  defp push_metrics(conn, token, body) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
    |> post(@path, Jason.encode!(body))
  end

  defp slug, do: "mx-#{System.unique_integer([:positive])}"

  test "a grant push is stored under the GRANT's project, server and placement", %{conn: conn} do
    s = slug()
    token = grant(s, "server4", placement: "ingest")

    conn =
      push_metrics(
        conn,
        token,
        payload([%{name: "users", kind: :gauge, value: 42, labels: %{tier: "pro"}}])
      )

    assert %{"ok" => true, "stored" => 1} = json_response(conn, 202)

    assert [
             %{
               name: "users",
               value: 42.0,
               server: "server4",
               placement: "ingest",
               labels_key: "tier=pro"
             }
           ] =
             AppMetrics.latest(s)
  end

  test "the shared fleet bearer is refused — it must never write a project's numbers", %{
    conn: conn
  } do
    conn = push_metrics(conn, @shared, payload([%{name: "users_total", kind: :gauge, value: 1}]))
    assert %{"error" => "grant_required"} = json_response(conn, 403)
  end

  test "a forged project slug in the payload is ignored: A's grant cannot write B", %{conn: conn} do
    a = slug()
    b = slug()
    token = grant(a, "server5")

    body =
      [%{name: "mrr_cents", kind: :gauge, value: 999}]
      |> payload()
      |> Map.merge(%{"project_slug" => b, "server_name" => "server4"})

    assert json_response(push_metrics(conn, token, body), 202)

    assert AppMetrics.latest(b) == []
    assert [%{server: "server5", value: 999.0}] = AppMetrics.latest(a)
  end

  test "a grant of another type, or without the heartbeat capability, is refused", %{conn: conn} do
    s = slug()

    other = grant(s, "server4", type: :project_domains, capabilities: [:domains_write])

    assert %{"error" => "not_a_runtime_grant"} =
             json_response(push_metrics(conn, other, payload([])), 403)

    weak = grant(s, "server5", capabilities: [])

    assert %{"error" => "missing_capability"} =
             json_response(push_metrics(build_conn(), weak, payload([])), 403)
  end

  test "no or a wrong bearer is a 401 from the pipeline", %{conn: conn} do
    assert json_response(push_metrics(conn, "nope", payload([])), 401)
  end

  test "one invalid metric rejects the WHOLE push with the reason, nothing stored", %{conn: conn} do
    s = slug()
    token = grant(s, "server4")

    body =
      payload([
        %{name: "users_total", kind: :gauge, value: 1},
        %{name: "Bad Name", kind: :gauge, value: 1}
      ])

    conn = push_metrics(conn, token, body)

    assert %{"error" => reason} = json_response(conn, 422)
    assert reason =~ "metric 1"
    assert AppMetrics.latest(s) == []
  end

  test "an oversized body is refused before parsing work matters", %{conn: conn} do
    token = grant(slug(), "server4")

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("content-length", "999999")
      |> post(@path, Jason.encode!(payload([])))

    assert json_response(conn, 413)
  end

  # B-5199: OpsCenter.RateLimiter (Hammer :ets, :fix_window) counts per window
  # div(now_ms, scale), aligned to the clock. Time left in the current one:
  defp ms_left_in_window(now_ms, scale), do: scale - rem(now_ms, scale)

  # Sleep into the next window when the current one has less than `min_ms`
  # left, so a burst of pushes cannot straddle two windows.
  defp await_window_room(scale, min_ms) do
    left = ms_left_in_window(System.system_time(:millisecond), scale)
    if left < min_ms, do: Process.sleep(left + 20)
  end

  test "ms_left_in_window/2 matches Hammer's clock-aligned windows" do
    assert ms_left_in_window(120_000, 60_000) == 60_000
    assert ms_left_in_window(179_999, 60_000) == 1
    assert ms_left_in_window(125_500, 60_000) == 54_500
  end

  test "more than 3 pushes per grant per minute are throttled", %{conn: conn} do
    await_window_room(60_000, 5_000)

    token = grant(slug(), "server4")
    body = payload([%{name: "users_total", kind: :gauge, value: 1}])

    for _ <- 1..3, do: assert(json_response(push_metrics(build_conn(), token, body), 202))
    assert %{"error" => reason} = json_response(push_metrics(conn, token, body), 429)
    assert reason =~ "per minute"
  end
end
