defmodule OpsCenter.Monitoring.Rules.AppDegradedTest do
  @moduledoc """
  Pure-core coverage (B-608): `findings/4` builds one finding per non-paused
  project with a degraded replica — `:critical` when ALL replicas are degraded,
  `:warning` when a peer still reads `ok`. The B-608 verdict is `app_status`;
  `degraded?/1` matches only the string `"degraded"` (nil = no callback).
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.AppDegraded

  defp replica(project_id, server_name, app_status, liveness \\ %{}) do
    %{
      project_id: project_id,
      server_id: "#{server_name}-id",
      metadata: %{"server_name" => server_name},
      app_status: app_status,
      liveness: liveness
    }
  end

  defp projects, do: %{"mm" => %{id: "mm", slug: "example_app"}}
  defp totals, do: %{"mm" => 2}

  test "degraded?/1 matches only the string \"degraded\"" do
    assert AppDegraded.degraded?(%{app_status: "degraded"})
    refute AppDegraded.degraded?(%{app_status: "ok"})
    refute AppDegraded.degraded?(%{app_status: nil})
  end

  test "one degraded of two → one warning finding (peer still serves)" do
    liveness = %{"db_ok" => false, "db_probe_ms" => 2500, "producers_ok" => true}
    degraded = [replica("mm", "server4", "degraded", liveness)]

    assert [f] = AppDegraded.findings(degraded, totals(), projects(), MapSet.new())
    assert f.scope_key == "example_app"
    assert f.severity == :warning
    assert f.message =~ "1/2"
    assert f.message =~ "app_status=degraded"
    assert f.metadata["degraded_count"] == 1
    assert f.metadata["replica_count"] == 2
    assert f.metadata["all_replicas_degraded"] == false
    assert f.metadata["degraded_servers"] == ["server4"]

    assert [%{"server" => "server4", "db_ok" => false, "db_probe_ms" => 2500}] =
             f.metadata["liveness_by_server"]
  end

  test "all replicas degraded → one critical finding (no healthy peer)" do
    degraded = [
      replica("mm", "server4", "degraded", %{"producers_ok" => false, "owned_backlog" => true}),
      replica("mm", "server5", "degraded", %{"producers_ok" => false, "owned_backlog" => true})
    ]

    assert [f] = AppDegraded.findings(degraded, totals(), projects(), MapSet.new())
    assert f.severity == :critical
    assert f.message =~ "ALL 2"
    assert f.metadata["all_replicas_degraded"] == true
    assert f.metadata["degraded_servers"] == ["server4", "server5"]
  end

  test "paused project → no finding" do
    degraded = [replica("mm", "server4", "degraded")]
    paused = MapSet.new(["mm"])

    assert AppDegraded.findings(degraded, totals(), projects(), paused) == []
  end

  test "degraded replica for an unknown project → no finding" do
    degraded = [replica("ghost", "server4", "degraded")]

    assert AppDegraded.findings(degraded, %{"ghost" => 1}, projects(), MapSet.new()) == []
  end

  test "no degraded replicas → no findings (rule auto-resolves)" do
    assert AppDegraded.findings([], totals(), projects(), MapSet.new()) == []
  end

  test "missing liveness blob is tolerated (elided keys, no crash)" do
    degraded = [replica("mm", "server4", "degraded", nil)]

    assert [f] = AppDegraded.findings(degraded, totals(), projects(), MapSet.new())
    assert [%{"server" => "server4", "db_ok" => nil}] = f.metadata["liveness_by_server"]
  end

  test "notify route, and still in shadow (observe-only soak)" do
    assert AppDegraded.route() == :notify
    assert DateTime.after?(AppDegraded.shadow_until(), ~U[2026-07-14 00:00:00Z])
  end
end
