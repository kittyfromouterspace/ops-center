defmodule OpsCenter.ControlPlane.Convergers.StaleReplicaReaperTest do
  @moduledoc """
  B-653 — pure decision core of the stale/orphan ReplicaState pruner. Exercises the
  staleness + no-backing-VM + covered-gate logic directly (no live RPC or DB), the
  same way the SwapLedger converger tests its core.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Convergers.StaleReplicaReaper, as: Reaper

  # 2026-07-19; the frozen server6 ghost's last heartbeat was 2026-07-16.
  @now ~U[2026-07-19 12:00:00Z]
  @old ~U[2026-07-16 04:03:45Z]
  @recent ~U[2026-07-19 11:58:00Z]

  defp rep(attrs) do
    Map.merge(
      %{
        id: "r1",
        project_id: "example_app",
        server_id: "s6",
        placement_name: "default",
        health: :down,
        observed_version: "cccb795a0000",
        last_heartbeat_at: @old
      },
      Map.new(attrs)
    )
  end

  describe "stale_down?/3" do
    test ":down with an old heartbeat is stale" do
      assert Reaper.stale_down?(rep(last_heartbeat_at: @old), @now, 6)
    end

    test ":down with a recent heartbeat (mid-swap) is NOT stale" do
      refute Reaper.stale_down?(rep(last_heartbeat_at: @recent), @now, 6)
    end

    test ":down with a nil heartbeat counts as stale (never heard from)" do
      assert Reaper.stale_down?(rep(last_heartbeat_at: nil), @now, 6)
    end

    test "a non-:down replica is never stale, however old" do
      refute Reaper.stale_down?(rep(health: :ok, last_heartbeat_at: @old), @now, 6)
      refute Reaper.stale_down?(rep(health: :degraded, last_heartbeat_at: @old), @now, 6)
    end
  end

  describe "no_backing_vm?/2" do
    test "a nil observed_version is treated as orphan (no VM to back it)" do
      assert Reaper.no_backing_vm?(nil, ["example-app-parse-776cd0835f91"])
    end

    test "no running VM name carrying the hash → orphan" do
      assert Reaper.no_backing_vm?("cccb795a0000", ["example-app-parse-776cd0835f91"])
    end

    test "a running VM carrying the hash → NOT orphan" do
      refute Reaper.no_backing_vm?("776cd0835f91", ["example-app-parse-776cd0835f91"])
    end
  end

  describe "confirm_orphans/4 (covered gate)" do
    setup do
      names = %{"s6" => "server6"}
      %{names: names}
    end

    test "a down-stale row on a COVERED server with no backing VM → a prune divergence", %{
      names: names
    } do
      down_stale = [rep(id: "ghost", observed_version: "cccb795a0000")]
      covered = MapSet.new(["server6"])
      running = %{"server6" => ["example-app-parse-776cd0835f91"]}

      assert [%{id: "ghost", server_name: "server6", placement_name: "default"}] =
               Reaper.confirm_orphans(down_stale, names, covered, running)
    end

    test "a row whose server was NOT covered by the scan is never pruned (fail-safe)", %{
      names: names
    } do
      down_stale = [rep(id: "ghost")]
      # server6 not in covered → the scan didn't see it → assume nothing.
      assert Reaper.confirm_orphans(down_stale, names, MapSet.new(), %{}) == []
    end

    test "a row whose hash IS still running is not pruned even if down-stale", %{names: names} do
      down_stale = [rep(id: "live", observed_version: "776cd0835f91")]
      covered = MapSet.new(["server6"])
      running = %{"server6" => ["example-app-parse-776cd0835f91"]}

      assert Reaper.confirm_orphans(down_stale, names, covered, running) == []
    end
  end

  describe "diagnose/1" do
    test "no down-stale rows → [] (no kernel-truth scan attempted)" do
      # All :ok / just-now-down → down_stale is empty → returns [] without RPC
      # (diagnose uses the real clock, so pin the heartbeat to now, not a fixture).
      replicas = [
        rep(health: :ok),
        rep(health: :down, last_heartbeat_at: DateTime.utc_now())
      ]

      assert Reaper.diagnose(%{replicas: replicas, server_names: %{"s6" => "server6"}}) == []
    end
  end
end
