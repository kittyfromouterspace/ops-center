defmodule OpsCenter.ControlPlane.Convergers.HostStorageTest do
  @moduledoc """
  B-630: the pure decision core of the host-storage backstop Converger. It fires
  ONLY when the build box shows fresh storage pressure AND the proven keep-policy
  (`gc_preview`) reports a non-empty, safe destroy set — a `:skip` preview (a
  confirmed-base read failed / an unsafe plan) always defers to the per-cycle GC.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Convergers.HostStorage

  defp fact(attrs) do
    Enum.into(attrs, %{
      collected_at: DateTime.utc_now(),
      worst_pool_cap_pct: 10,
      meili_mount_pct: 10
    })
  end

  describe "under_pressure?/1" do
    test "a fresh fact breaching the pool-cap threshold is pressure" do
      assert HostStorage.under_pressure?(fact(worst_pool_cap_pct: 85))
    end

    test "a fresh fact breaching the meili-mount threshold is pressure" do
      assert HostStorage.under_pressure?(fact(meili_mount_pct: 90))
    end

    test "a fresh, well-under-threshold fact is NOT pressure" do
      refute HostStorage.under_pressure?(fact(worst_pool_cap_pct: 50, meili_mount_pct: 50))
    end

    test "a STALE fact is never pressure (fail-safe — no destructive backstop on old data)" do
      stale =
        fact(worst_pool_cap_pct: 99, collected_at: DateTime.shift(DateTime.utc_now(), hour: -1))

      refute HostStorage.under_pressure?(stale)
    end

    test "a nil fact (host never reported) is never pressure" do
      refute HostStorage.under_pressure?(nil)
    end

    test "nil scalars don't crash (treated as 0)" do
      refute HostStorage.under_pressure?(fact(worst_pool_cap_pct: nil, meili_mount_pct: nil))
    end
  end

  describe "diagnose_from/3" do
    test "no pressure → no divergence, whatever the preview says" do
      assert HostStorage.diagnose_from(false, {:ok, %{destroy: ["a", "b"], keep: []}}, "server6") ==
               []
    end

    test "pressure + a non-empty destroy set → one divergence carrying keep + destroy" do
      preview = {:ok, %{destroy: ["old1", "old2"], keep: ["base", "new"]}}

      assert [%{server: "server6", destroy: ["old1", "old2"], keep: ["base", "new"]}] =
               HostStorage.diagnose_from(true, preview, "server6")
    end

    test "pressure but an EMPTY destroy set → no divergence (per-cycle GC is keeping up)" do
      assert HostStorage.diagnose_from(true, {:ok, %{destroy: [], keep: ["base"]}}, "server6") ==
               []
    end

    test "pressure but a :skip preview (confirmed-base read failed) → NO divergence (defer to per-cycle caution)" do
      assert HostStorage.diagnose_from(
               true,
               {:skip, {:confirmed_base_read_failed, [:error]}},
               "server6"
             ) == []
    end

    test "pressure but a :skip preview (unsafe plan) → NO divergence" do
      assert HostStorage.diagnose_from(true, {:skip, {:unsafe_plan, ["base"]}}, "server6") == []
    end
  end
end
