defmodule OpsCenterWeb.Api.CronCheckinControllerTest do
  @moduledoc """
  B-42: `POST /api/internal/crons/:cron/checkin`. Real capability grants
  through the real internal-API pipeline (VerifyInternalToken and
  GrantRouteScope); no stubbed auth.
  """

  use OpsCenterWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import OpsCenter.CronFixtures

  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.Domain.CronRun

  require Ash.Query

  @shared "shared-fleet-bearer-for-tests"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @shared)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :internal_api_token, prev),
        else: Application.delete_env(:ops_center, :internal_api_token)
    end)

    project = project!()

    cron =
      cron!(project, %{
        name: "nightly-export",
        kind: :checkin,
        path: nil,
        schedule: "* * * * *",
        grace_s: 600
      })

    %{project: project, cron: cron}
  end

  defp grant(slug, opts \\ []) do
    {:ok, _grant, token} =
      CapabilityGrants.issue(Keyword.get(opts, :type, :runtime_heartbeat),
        subject: "#{slug}@server1",
        slug: slug,
        server_name: "server1",
        capabilities: Keyword.get(opts, :capabilities, [:heartbeat_write])
      )

    token
  end

  defp checkin(conn, token, cron_name, body) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
    |> post("/api/internal/crons/#{cron_name}/checkin", Jason.encode!(body))
  end

  defp runs(cron), do: CronRun |> Ash.Query.filter(cron_id == ^cron.id) |> Ash.read!(authorize?: false)

  test "a success from the project's own grant is recorded as a succeeded check-in", %{
    conn: conn,
    project: p,
    cron: c
  } do
    conn = checkin(conn, grant(p.slug), c.name, %{status: "success", duration_ms: 1234})

    assert %{"ok" => true, "status" => "succeeded"} = json_response(conn, 202)
    assert [%{trigger: :checkin, status: :succeeded, duration_ms: 1234}] = runs(c)
  end

  test "start then success lands on one row", %{conn: conn, project: p, cron: c} do
    token = grant(p.slug)
    assert json_response(checkin(conn, token, c.name, %{status: "start"}), 202)
    assert [%{status: :running}] = runs(c)

    assert json_response(checkin(build_conn(), token, c.name, %{status: "success"}), 202)
    assert [%{status: :succeeded, finished_at: %DateTime{}}] = runs(c)
  end

  test "fail is recorded as failed", %{conn: conn, project: p, cron: c} do
    assert json_response(checkin(conn, grant(p.slug), c.name, %{status: "fail"}), 202)
    assert [%{status: :failed}] = runs(c)
  end

  test "the shared fleet bearer is refused", %{conn: conn, cron: c} do
    conn = checkin(conn, @shared, c.name, %{status: "success"})
    assert %{"ok" => false, "error" => "grant_required"} = json_response(conn, 403)
    assert runs(c) == []
  end

  test "no bearer at all is refused", %{conn: conn, cron: c} do
    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/api/internal/crons/#{c.name}/checkin", Jason.encode!(%{status: "success"}))

    assert conn.status == 401
    assert runs(c) == []
  end

  test "a grant of another type is refused", %{conn: conn, project: p, cron: c} do
    token = grant(p.slug, type: :project_domains, capabilities: [:domains_write])
    conn = checkin(conn, token, c.name, %{status: "success"})
    assert conn.status == 403
    assert runs(c) == []
  end

  test "a runtime grant without heartbeat_write is refused", %{conn: conn, project: p, cron: c} do
    conn = checkin(conn, grant(p.slug, capabilities: []), c.name, %{status: "success"})
    assert %{"error" => "missing_capability"} = json_response(conn, 403)
    assert runs(c) == []
  end

  test "another project's grant cannot check in this project's cron", %{conn: conn, cron: c} do
    other = project!()
    conn = checkin(conn, grant(other.slug), c.name, %{status: "success"})
    assert %{"error" => "unknown_cron"} = json_response(conn, 404)
    assert runs(c) == []
  end

  test "an http cron cannot be checked in", %{conn: conn, project: p} do
    http = cron!(p, %{name: "cleanup"})
    conn = checkin(conn, grant(p.slug), http.name, %{status: "success"})
    assert %{"error" => "unknown_cron"} = json_response(conn, 404)
    assert runs(http) == []
  end

  test "an unknown status is refused", %{conn: conn, project: p, cron: c} do
    conn = checkin(conn, grant(p.slug), c.name, %{status: "done"})
    assert %{"error" => "status must be start, success or fail"} = json_response(conn, 422)
    assert runs(c) == []
  end

  test "nothing from the body is stored or logged but status, duration and a short error class",
       %{
         conn: conn,
         project: p,
         cron: c
       } do
    token = grant(p.slug)

    log =
      capture_log(fn ->
        checkin(conn, token, c.name, %{
          status: "fail",
          error: "customer jane.doe@example.org has no address",
          output: "row 17: Jane Doe, 1 Example Street"
        })
      end)

    assert [%{status: :failed, error: nil}] = runs(c)
    refute log =~ "jane.doe"
    refute log =~ "Jane Doe"
    refute log =~ "Example Street"

    assert json_response(
             checkin(build_conn(), token, c.name, %{status: "fail", error: "PDOException"}),
             202
           )

    assert [%{error: "PDOException"}] = runs(c)
  end

  test "more than the per-grant budget per minute is throttled", %{
    conn: conn,
    project: p,
    cron: c
  } do
    token = grant(p.slug)
    statuses = for _ <- 1..121, do: checkin(conn, token, c.name, %{status: "start"}).status
    assert Enum.count(statuses, &(&1 == 429)) == 1
  end
end
