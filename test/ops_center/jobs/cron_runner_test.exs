defmodule OpsCenter.Jobs.CronRunnerTest do
  @moduledoc """
  B-21: one cron slot, sent to a healthy replica.

  Fail over only when the request never reached the app (connection refused,
  502/503): a timeout or another 5xx may have run the job, and running it twice
  is worse than recording a failure. The trigger secret is resolved from the
  project's own binding and never appears in the run row or the log.
  """
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import ExUnit.CaptureLog
  import OpsCenter.CronFixtures

  alias OpsCenter.Domain.CronRun
  alias OpsCenter.Jobs.CronRunner

  require Ash.Query

  setup do
    Application.put_env(:ops_center, :cron_http_opts, plug: {Req.Test, CronRunner})
    on_exit(fn -> Application.delete_env(:ops_center, :cron_http_opts) end)

    project = project!()
    server = server!()
    secret = trigger_secret!(project)
    %{project: project, server: server, secret: secret}
  end

  defp args(cron, slot \\ ~U[2026-12-23 10:20:00Z], trigger \\ "schedule"),
    do: %{"cron_id" => cron.id, "slot_at" => DateTime.to_iso8601(slot), "trigger" => trigger}

  defp runs(cron), do: CronRun |> Ash.Query.filter(cron_id == ^cron.id) |> Ash.read!(authorize?: false)

  defp stub(fun), do: Req.Test.stub(CronRunner, fun)

  test "sends the request with the bearer and records success", ctx do
    replica!(ctx.project, server!(), "172.20.1.10")
    cron = cron!(ctx.project, %{secret_env: "CRON_SECRET", path: "/api/cron/cleanup"})
    me = self()

    stub(fn conn ->
      send(
        me,
        {:hit, conn.host, conn.port, conn.method, conn.request_path, Plug.Conn.get_req_header(conn, "authorization")}
      )

      Req.Test.json(conn, %{ok: true})
    end)

    log = capture_log(fn -> assert :ok = perform_job(CronRunner, args(cron)) end)

    bearer = "Bearer " <> ctx.secret
    assert_received {:hit, "172.20.1.10", 3000, "POST", "/api/cron/cleanup", [^bearer]}
    [run] = runs(cron)
    assert run.status == :succeeded
    assert run.http_status == 200
    assert run.replica == "172.20.1.10"
    assert is_integer(run.duration_ms)
    refute log =~ ctx.secret
    refute inspect(run) =~ ctx.secret
  end

  test "a custom header carries the raw value", ctx do
    replica!(ctx.project, server!(), "172.20.1.10")

    cron =
      cron!(ctx.project, %{secret_env: "CRON_SECRET", auth_header: "x-cron-token", method: :get})

    me = self()

    stub(fn conn ->
      send(me, {:hit, conn.method, Plug.Conn.get_req_header(conn, "x-cron-token")})
      Plug.Conn.send_resp(conn, 204, "")
    end)

    assert :ok = perform_job(CronRunner, args(cron))
    secret = ctx.secret
    assert_received {:hit, "GET", [^secret]}
    assert [%{status: :succeeded, http_status: 204}] = runs(cron)
  end

  test "fails over to the next replica on connection refused and 503", ctx do
    replica!(ctx.project, server!(), "172.20.1.11", %{last_heartbeat_at: DateTime.utc_now()})

    replica!(ctx.project, server!(), "172.20.1.12", %{
      last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -10)
    })

    replica!(ctx.project, server!(), "172.20.1.13", %{
      last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -20)
    })

    cron = cron!(ctx.project)

    stub(fn conn ->
      case conn.host do
        "172.20.1.11" -> Req.Test.transport_error(conn, :econnrefused)
        "172.20.1.12" -> Plug.Conn.send_resp(conn, 503, "draining")
        "172.20.1.13" -> Plug.Conn.send_resp(conn, 200, "ok")
      end
    end)

    assert :ok = perform_job(CronRunner, args(cron))
    assert [%{status: :succeeded, replica: "172.20.1.13"}] = runs(cron)
  end

  test "does not fail over on a 500: the job may have run", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")

    replica!(ctx.project, server!(), "172.20.1.12", %{
      last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -10)
    })

    cron = cron!(ctx.project)
    me = self()

    stub(fn conn ->
      send(me, {:hit, conn.host})
      Plug.Conn.send_resp(conn, 500, "boom")
    end)

    assert :ok = perform_job(CronRunner, args(cron))
    assert_received {:hit, _}
    refute_received {:hit, _}
    assert [%{status: :failed, http_status: 500}] = runs(cron)
  end

  test "does not fail over on a timeout", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")

    replica!(ctx.project, server!(), "172.20.1.12", %{
      last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -10)
    })

    cron = cron!(ctx.project)
    me = self()

    stub(fn conn ->
      send(me, {:hit, conn.host})
      Req.Test.transport_error(conn, :timeout)
    end)

    assert :ok = perform_job(CronRunner, args(cron))
    assert_received {:hit, _}
    refute_received {:hit, _}
    assert [%{status: :timeout}] = runs(cron)
  end

  test "no fresh HTTP replica is recorded as no_replica", ctx do
    replica!(ctx.project, server!(), "172.20.1.11", %{
      last_heartbeat_at: DateTime.shift(DateTime.utc_now(), hour: -1)
    })

    cron = cron!(ctx.project)
    stub(fn _conn -> flunk("no request expected") end)

    assert :ok = perform_job(CronRunner, args(cron))
    assert [%{status: :no_replica}] = runs(cron)
  end

  test "a missing secret binding fails without a request and without a value in the error", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")
    cron = cron!(ctx.project, %{secret_env: "NOT_BOUND"})
    stub(fn _conn -> flunk("no request expected") end)

    assert :ok = perform_job(CronRunner, args(cron))
    assert [%{status: :failed, error: error}] = runs(cron)
    assert error =~ "NOT_BOUND"
  end

  test "a slot runs once: a duplicate job for the same slot does nothing", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")
    cron = cron!(ctx.project)
    me = self()

    stub(fn conn ->
      send(me, :hit)
      Plug.Conn.send_resp(conn, 200, "ok")
    end)

    assert :ok = perform_job(CronRunner, args(cron))
    assert :ok = perform_job(CronRunner, args(cron))
    assert_received :hit
    refute_received :hit
    assert [_] = runs(cron)
  end

  test "overlap :skip records the slot as skipped while a run is in flight", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")
    cron = cron!(ctx.project)

    CronRun.start!(
      %{
        cron_id: cron.id,
        project_id: ctx.project.id,
        slot_at: ~U[2026-12-23 10:10:00Z],
        started_at: DateTime.utc_now()
      },
      authorize?: false
    )

    stub(fn _conn -> flunk("no request expected") end)

    assert :ok = perform_job(CronRunner, args(cron))
    slot = ~U[2026-12-23 10:20:00Z]

    assert [%{status: :skipped_overlap}] =
             Enum.filter(runs(cron), &(DateTime.compare(&1.slot_at, slot) == :eq))
  end

  test "overlap :allow runs alongside an in-flight run", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")
    cron = cron!(ctx.project, %{overlap: :allow})

    CronRun.start!(
      %{
        cron_id: cron.id,
        project_id: ctx.project.id,
        slot_at: ~U[2026-12-23 10:10:00Z],
        started_at: DateTime.utc_now()
      },
      authorize?: false
    )

    stub(fn conn -> Plug.Conn.send_resp(conn, 200, "ok") end)
    assert :ok = perform_job(CronRunner, args(cron))
    slot = ~U[2026-12-23 10:20:00Z]

    assert [%{status: :succeeded}] =
             Enum.filter(runs(cron), &(DateTime.compare(&1.slot_at, slot) == :eq))
  end

  test "a stale in-flight row (older than the timeout) does not block forever", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")
    cron = cron!(ctx.project, %{timeout_s: 60})

    CronRun.start!(
      %{
        cron_id: cron.id,
        project_id: ctx.project.id,
        slot_at: ~U[2026-12-23 10:10:00Z],
        started_at: DateTime.shift(DateTime.utc_now(), hour: -1)
      },
      authorize?: false
    )

    stub(fn conn -> Plug.Conn.send_resp(conn, 200, "ok") end)
    assert :ok = perform_job(CronRunner, args(cron))
    slot = ~U[2026-12-23 10:20:00Z]

    assert [%{status: :succeeded}] =
             Enum.filter(runs(cron), &(DateTime.compare(&1.slot_at, slot) == :eq))
  end

  test "retry: true returns an error so Oban retries; the same row counts attempts", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")
    cron = cron!(ctx.project, %{retry: true})
    stub(fn conn -> Plug.Conn.send_resp(conn, 500, "boom") end)

    assert {:error, _} = perform_job(CronRunner, args(cron), attempt: 1)
    stub(fn conn -> Plug.Conn.send_resp(conn, 200, "ok") end)
    assert :ok = perform_job(CronRunner, args(cron), attempt: 2)
    assert [%{status: :succeeded, attempts: 2}] = runs(cron)
  end

  test "a deleted cron is a no-op", ctx do
    cron = cron!(ctx.project)
    Ash.destroy!(cron, authorize?: false)
    assert :ok = perform_job(CronRunner, args(cron))
  end

  # B-21 review: a reset can arrive after the app already got the request, so
  # failing over could run the job twice.
  test "does not fail over on a connection reset: the request may have reached the app", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")

    replica!(ctx.project, server!(), "172.20.1.12", %{
      last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -10)
    })

    cron = cron!(ctx.project)
    me = self()

    stub(fn conn ->
      send(me, {:hit, conn.host})
      Req.Test.transport_error(conn, :econnreset)
    end)

    assert :ok = perform_job(CronRunner, args(cron))
    assert_received {:hit, _}
    refute_received {:hit, _}
    assert [%{status: :failed}] = runs(cron)
  end

  test "a closed connection is final too", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")

    replica!(ctx.project, server!(), "172.20.1.12", %{
      last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -10)
    })

    cron = cron!(ctx.project)
    me = self()

    stub(fn conn ->
      send(me, {:hit, conn.host})
      Req.Test.transport_error(conn, :closed)
    end)

    assert :ok = perform_job(CronRunner, args(cron))
    assert_received {:hit, _}
    refute_received {:hit, _}
  end

  test "a path with a query string is called with its query", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")
    cron = cron!(ctx.project, %{path: "/api/cron/cleanup?batch=50"})
    me = self()

    stub(fn conn ->
      send(me, {:req, conn.request_path, conn.query_string})
      Plug.Conn.send_resp(conn, 200, "ok")
    end)

    assert :ok = perform_job(CronRunner, args(cron))
    assert_received {:req, "/api/cron/cleanup", "batch=50"}
  end

  # B-21 review (GDPR): an app may echo records in its answer. The body never
  # goes into the log line (shipped to VictoriaLogs) nor into the run row.
  test "no response body in the log line or the run row, on success or failure", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")
    Logger.put_module_level(CronRunner, :info)
    on_exit(fn -> Logger.delete_module_level(CronRunner) end)

    for {status, name} <- [{200, "ok-run"}, {500, "fail-run"}] do
      cron = cron!(ctx.project, %{name: name})

      stub(fn conn ->
        Plug.Conn.send_resp(conn, status, "member jane.doe@example.org diet:vegan")
      end)

      log = capture_log([level: :info], fn -> perform_job(CronRunner, args(cron)) end)

      refute log =~ "jane.doe", "body text in the log line for HTTP #{status}"
      refute log =~ "vegan"
      [run] = runs(cron)
      refute to_string(run.error) =~ "jane.doe"
      assert run.http_status == status
    end
  end

  test "writes one structured log line per run", ctx do
    replica!(ctx.project, server!(), "172.20.1.11")
    cron = cron!(ctx.project, %{name: "nightly"})
    stub(fn conn -> Plug.Conn.send_resp(conn, 200, "ok") end)

    # The test env's primary level drops :info; let this module through.
    Logger.put_module_level(CronRunner, :info)
    on_exit(fn -> Logger.delete_module_level(CronRunner) end)

    log =
      capture_log([level: :info, metadata: [:component, :project, :cron]], fn ->
        perform_job(CronRunner, args(cron))
      end)

    assert log =~ "component=cron"
    assert log =~ "project=#{ctx.project.slug}"
    assert log =~ "cron=nightly"
    assert log =~ "succeeded"
  end
end
