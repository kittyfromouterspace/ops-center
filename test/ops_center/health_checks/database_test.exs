defmodule OpsCenter.HealthChecks.DatabaseTest do
  @moduledoc """
  Playbook P6 / Incident 2026-05-18.

  The load-bearing assertion here is NOT that the check works — it is that a
  FAILING check leaves `/health` at HTTP 200. HAProxy uses `/health` as a
  liveness probe; if a DB blip can flip it to 503 the backend is yanked and
  users get 5xx, which is exactly the 2026-05-18 outage.

  This is deliberately verified against HealthPlug's real behaviour rather
  than trusted from its moduledoc — the previous config comment asserted the
  opposite behaviour and was wrong for 14 months.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.HealthChecks.Database

  setup do
    prev_checks = Application.get_env(:ops_center_runtime, :health_checks, [])
    prev_mode = Application.get_env(:ops_center_runtime, :custom_checks_mode)

    on_exit(fn ->
      Application.put_env(:ops_center_runtime, :health_checks, prev_checks)

      if prev_mode,
        do: Application.put_env(:ops_center_runtime, :custom_checks_mode, prev_mode),
        else: Application.delete_env(:ops_center_runtime, :custom_checks_mode)
    end)

    :ok
  end

  describe "check/0" do
    test "returns :ok when the database answers" do
      assert Database.check() == :ok
    end

    test "reports the check under a stable name" do
      assert Database.name() == "database"
    end
  end

  describe "the P6 contract: a failing DB check must NOT flip /health to 503" do
    defmodule AlwaysFailingCheck do
      @moduledoc false
      @behaviour OpsCenter.Runtime.HealthCheck

      @impl true
      def name, do: "database"
      @impl true
      def check, do: {:error, "database: simulated Patroni failover blip"}
    end

    setup do
      Application.put_env(:ops_center_runtime, :health_checks, [AlwaysFailingCheck])
      Application.put_env(:ops_center_runtime, :custom_checks_mode, :informational)
      :ok
    end

    test "a failing check still returns HTTP 200" do
      conn = call_health()

      assert conn.status == 200,
             "a failing custom check flipped /health to #{conn.status} — this is the " <>
               "2026-05-18 outage: HAProxy yanks the backend on a DB blip"
    end

    test "the failure IS visible in the body, which is the point of registering it" do
      body = conn_body(call_health())

      assert body["status"] == "ok"
      assert get_in(body, ["checks", "database", "status"]) == "error"
      assert get_in(body, ["checks", "database", "message"]) =~ "simulated"
    end

    test "strict mode WOULD 503 — proving the informational setting is what protects us" do
      # Not an endorsement of strict mode; it pins down that the safety comes
      # from `custom_checks_mode: :informational` being set explicitly, and
      # would be lost if that config were dropped.
      Application.put_env(:ops_center_runtime, :custom_checks_mode, :strict)

      assert call_health().status == 503
    end
  end

  defp call_health do
    :get
    |> Phoenix.ConnTest.build_conn("/health", nil)
    |> OpsCenter.Runtime.HealthPlug.call([])
  end

  defp conn_body(conn), do: Jason.decode!(conn.resp_body)
end
