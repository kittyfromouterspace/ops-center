defmodule OpsCenterWeb.Api.StepTimingsControllerTest do
  @moduledoc """
  B-2321 P2: the gate runner posts gate step timings and reads back the
  stats its gate deadline is derived from, under a `:gate_runner` grant only.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.Repo
  alias OpsCenter.StepTimings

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

  defp authed(conn, caps \\ [:record_step_timings, :read_step_timings]) do
    {:ok, _grant, token} =
      CapabilityGrants.issue(:gate_runner,
        subject: "coding_agent/gate_runner",
        slug: "coding_agent",
        capabilities: caps
      )

    put_req_header(conn, "authorization", "Bearer #{token}")
  end

  defp body(overrides \\ %{}) do
    Map.merge(
      %{
        "project" => "gproj",
        "run_ref" => "gate:#{System.unique_integer([:positive])}",
        "source_ref" => "abc123",
        "runner" => "coding-agent-vm",
        "cold" => false,
        "outcome" => "ok",
        "total_ms" => 100_000,
        "steps" => [
          %{"step" => "format", "duration_ms" => 2_000, "outcome" => "ok"},
          %{"step" => "test", "duration_ms" => 90_000, "outcome" => "ok"}
        ]
      },
      overrides
    )
  end

  describe "auth" do
    test "no bearer is 401", %{conn: conn} do
      assert conn |> post("/api/internal/step_timings", body()) |> json_response(401)
    end

    test "the shared bearer is refused", %{conn: conn} do
      conn = put_req_header(conn, "authorization", "Bearer #{@token}")
      assert conn |> post("/api/internal/step_timings", body()) |> json_response(403)
      assert conn |> get("/api/internal/step_timings/gproj/gate") |> json_response(403)
    end

    test "another grant type is refused", %{conn: conn} do
      {:ok, _grant, token} =
        CapabilityGrants.issue(:project_domains,
          subject: "x/domains",
          slug: "x",
          capabilities: [:domains_write]
        )

      conn = put_req_header(conn, "authorization", "Bearer #{token}")
      assert conn |> post("/api/internal/step_timings", body()) |> json_response(403)
    end

    test "a read-only grant cannot post", %{conn: conn} do
      conn = authed(conn, [:read_step_timings])
      assert conn |> post("/api/internal/step_timings", body()) |> json_response(403)
      assert conn |> get("/api/internal/step_timings/gproj/gate") |> json_response(200)
    end
  end

  describe "create" do
    test "records steps plus total, idempotently", %{conn: conn} do
      conn = authed(conn)
      b = body()

      assert %{"rows" => 3, "inserted" => 3} =
               conn |> post("/api/internal/step_timings", b) |> json_response(201)

      assert %{"inserted" => 0} =
               conn |> post("/api/internal/step_timings", b) |> json_response(201)

      %{rows: rows} =
        Repo.query!(
          "SELECT step, duration_ms, kind, outcome FROM step_timings WHERE run_ref = $1 ORDER BY step",
          [b["run_ref"]]
        )

      assert rows == [
               ["format", 2_000, "gate", "ok"],
               ["test", 90_000, "gate", "ok"],
               ["total", 100_000, "gate", "ok"]
             ]
    end

    test "rejects a malformed body", %{conn: conn} do
      conn = authed(conn)

      for bad <- [
            %{"run_ref" => "build_queue:1"},
            %{"project" => "Not A Slug"},
            %{"total_ms" => -1},
            %{"outcome" => "exploded"},
            %{"steps" => [%{"step" => "total", "duration_ms" => 1}]},
            %{"steps" => [%{"step" => "x", "duration_ms" => "slow"}]}
          ] do
        assert conn |> post("/api/internal/step_timings", body(bad)) |> json_response(422),
               "expected 422 for #{inspect(bad)}"
      end
    end
  end

  describe "show" do
    test "warm, cold and timeouts since the last success", %{conn: conn} do
      conn = authed(conn)

      for _ <- 1..3, do: post(conn, "/api/internal/step_timings", body())
      post(conn, "/api/internal/step_timings", body(%{"cold" => true, "total_ms" => 500_000}))

      assert %{
               "warm" => %{"runs" => 3, "steps" => %{"total" => %{"p90_ms" => 100_000}}},
               "cold" => %{"runs" => 1},
               "timeouts" => %{"n" => 0}
             } = conn |> get("/api/internal/step_timings/gproj/gate") |> json_response(200)

      # A timeout after the last success shows up; a later success clears it.
      timed_out =
        body(%{"outcome" => "timeout", "total_ms" => 2_700_000, "steps" => []})

      {:ok, rows} =
        StepTimings.gate_rows(timed_out, DateTime.shift(DateTime.utc_now(), second: 1))

      StepTimings.record(rows)

      assert %{"timeouts" => %{"n" => 1, "max_ms" => 2_700_000}} =
               conn |> get("/api/internal/step_timings/gproj/gate") |> json_response(200)

      {:ok, rows} = StepTimings.gate_rows(body(), DateTime.shift(DateTime.utc_now(), second: 2))
      StepTimings.record(rows)

      assert %{"timeouts" => %{"n" => 0}} =
               conn |> get("/api/internal/step_timings/gproj/gate") |> json_response(200)
    end

    test "unknown kind is 404", %{conn: conn} do
      assert conn
             |> authed()
             |> get("/api/internal/step_timings/gproj/vm_start")
             |> json_response(404)
    end
  end
end
