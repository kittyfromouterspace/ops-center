defmodule OpsCenter.ControlPlane.Convergers.DiskPressureTest do
  @moduledoc "B-656: the pure recycle-safety decision core of the disk-pressure backstop."
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Convergers.DiskPressure

  # ~95% full, fresh, serving, flush-safe by default.
  defp replica(overrides) do
    Map.merge(
      %{
        project_id: "p1",
        server_id: "s1",
        placement_name: "web",
        observed_version: "abc123def456",
        health: :ok,
        last_heartbeat_at: DateTime.utc_now(),
        disk_used_mb: 7800,
        disk_total_mb: 8192,
        undurable_bytes: 0
      },
      Map.new(overrides)
    )
  end

  describe "flush_safe?/1 — the data-loss gate" do
    test "true ONLY when undurable_bytes is exactly 0" do
      assert DiskPressure.flush_safe?(replica(undurable_bytes: 0))
      refute DiskPressure.flush_safe?(replica(undurable_bytes: 4096))
      # nil = no reporter → unknown → NOT safe.
      refute DiskPressure.flush_safe?(replica(undurable_bytes: nil))
    end
  end

  describe "pressured?/1" do
    test "fresh, present, >= critical → true" do
      assert DiskPressure.pressured?(replica([]))
    end

    test "below critical → false" do
      refute DiskPressure.pressured?(replica(disk_used_mb: 6000))
    end

    test "not present (down) → false" do
      refute DiskPressure.pressured?(replica(health: :down))
    end

    test "stale heartbeat → false" do
      stale = DateTime.shift(DateTime.utc_now(), minute: -10)
      refute DiskPressure.pressured?(replica(last_heartbeat_at: stale))
    end
  end

  describe "recycle_safe?/3 — the full invariant" do
    setup do
      # A healthy same-placement peer on a DIFFERENT, non-draining server.
      {:ok, peer: replica(server_id: "s2")}
    end

    test "pressured + flush-safe + healthy peer + not draining → true", %{peer: peer} do
      r = replica([])
      assert DiskPressure.recycle_safe?(r, [r, peer], MapSet.new())
    end

    test "un-durable bytes present → NEVER a target (would lose data)", %{peer: peer} do
      r = replica(undurable_bytes: 4096)
      refute DiskPressure.recycle_safe?(r, [r, peer], MapSet.new())
    end

    test "nil undurable (no reporter) → NEVER a target", %{peer: peer} do
      r = replica(undurable_bytes: nil)
      refute DiskPressure.recycle_safe?(r, [r, peer], MapSet.new())
    end

    test "no healthy peer (last serving replica) → false" do
      r = replica([])
      refute DiskPressure.recycle_safe?(r, [r], MapSet.new())
    end

    test "on a draining host → false (Vacate owns those)", %{peer: peer} do
      r = replica([])
      refute DiskPressure.recycle_safe?(r, [r, peer], MapSet.new(["s1"]))
    end

    test "not pressured → false even if flush-safe with a peer", %{peer: peer} do
      r = replica(disk_used_mb: 5000)
      refute DiskPressure.recycle_safe?(r, [r, peer], MapSet.new())
    end
  end
end
