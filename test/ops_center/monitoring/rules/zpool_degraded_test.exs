defmodule OpsCenter.Monitoring.Rules.ZpoolDegradedTest do
  @moduledoc """
  B-852 — a zpool that is not ONLINE.

  The load-bearing property is that geometry decides severity: a fault on a
  mirror is a resilver, a fault on a single-disk pool is data loss, and one
  severity for both would be wrong in one direction or the other.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.ZpoolDegraded

  defp pool(attrs) do
    Map.merge(
      %{
        "name" => "rpool",
        "health" => "ONLINE",
        "redundant" => true,
        "vdev_type" => "mirror",
        "rotational" => false,
        "cap_pct" => 50
      },
      Map.new(attrs)
    )
  end

  defp fact(pools, opts \\ []) do
    %{
      server_name: Keyword.get(opts, :server, "server4"),
      collected_at: Keyword.get(opts, :collected_at, DateTime.utc_now()),
      pools: pools
    }
  end

  describe "healthy fleet is silent" do
    test "the fleet as measured 2026-07-30 produces nothing" do
      # server4/6/7: one mirrored rpool. server5: mirrored rpool + two
      # single-disk data pools, all ONLINE.
      s4 = fact([pool(%{"name" => "bpool"}), pool(%{"name" => "rpool"})])

      s5 =
        fact(
          [
            pool(%{"name" => "bpool"}),
            pool(%{"name" => "rpool"}),
            pool(%{"name" => "hot", "redundant" => false, "vdev_type" => "disk"}),
            pool(%{
              "name" => "cold",
              "redundant" => false,
              "vdev_type" => "disk",
              "rotational" => true
            })
          ],
          server: "server5"
        )

      assert ZpoolDegraded.findings_for(s4) == []
      assert ZpoolDegraded.findings_for(s5) == []
    end

    test "a pool WITHOUT redundancy is not an alert on its own" do
      # server5 would be permanently amber, and an always-amber hygiene signal
      # teaches people to ignore hygiene signals (B-819 / B-826 / B-836).
      f = fact([pool(%{"name" => "hot", "redundant" => false})])

      assert ZpoolDegraded.findings_for(f) == []
    end
  end

  describe "geometry decides severity" do
    test "DEGRADED on a mirror is a warning — it can be resilvered" do
      f = fact([pool(%{"health" => "DEGRADED", "redundant" => true})])

      assert [finding] = ZpoolDegraded.findings_for(f)
      assert finding.severity == :warning
      assert finding.message =~ "resilver"
    end

    test "DEGRADED on a single-disk pool is CRITICAL — nothing to resilver from" do
      f = fact([pool(%{"name" => "hot", "health" => "DEGRADED", "redundant" => false})])

      assert [finding] = ZpoolDegraded.findings_for(f)
      assert finding.severity == :critical
      assert finding.message =~ "NO REDUNDANCY"
      assert finding.message =~ "treat its contents as lost"
    end

    test "FAULTED is critical even on a mirror — the loss has already happened" do
      f = fact([pool(%{"health" => "FAULTED", "redundant" => true})])

      assert [%{severity: :critical}] = ZpoolDegraded.findings_for(f)
    end

    test "UNKNOWN geometry fails toward the LOUDER severity" do
      # An older fusebox reports no `redundant` key. For a rule about data loss,
      # "I could not read the shape" must not soften a real fault.
      f = fact([pool(%{"health" => "DEGRADED", "redundant" => nil})])

      assert [finding] = ZpoolDegraded.findings_for(f)
      assert finding.severity == :critical
      assert finding.message =~ "could not be determined"
    end
  end

  describe "the finding" do
    test "carries the geometry so nobody has to look it up mid-incident" do
      f =
        fact(
          [
            pool(%{
              "name" => "cold",
              "health" => "FAULTED",
              "redundant" => false,
              "vdev_type" => "disk",
              "rotational" => true,
              "devices" => ["ata-TOSHIBA_MG03ACA200_65CAK5IDF"]
            })
          ],
          server: "server5"
        )

      assert [finding] = ZpoolDegraded.findings_for(f)
      assert finding.metadata["pool"] == "cold"
      assert finding.metadata["server"] == "server5"
      assert finding.metadata["redundant"] == false
      assert finding.metadata["devices"] == ["ata-TOSHIBA_MG03ACA200_65CAK5IDF"]
      assert finding.message =~ "spinning disk"
    end

    test "scopes per (pool, host) so two faults are two alerts" do
      a = ZpoolDegraded.findings_for(fact([pool(%{"health" => "DEGRADED"})], server: "server4"))
      b = ZpoolDegraded.findings_for(fact([pool(%{"health" => "DEGRADED"})], server: "server5"))

      assert hd(a).scope_key != hd(b).scope_key
    end

    test "several unhealthy pools on one host each report" do
      f =
        fact([
          pool(%{"name" => "hot", "health" => "DEGRADED", "redundant" => false}),
          pool(%{"name" => "cold", "health" => "FAULTED", "redundant" => false}),
          pool(%{"name" => "rpool", "health" => "ONLINE"})
        ])

      assert length(ZpoolDegraded.findings_for(f)) == 2
    end
  end

  describe "stale facts" do
    test "a host we have not heard from is not this rule's business" do
      # That belongs to FuseboxHostHealth. Reporting a stale pool state here
      # would alert about the observer, not the storage.
      old = DateTime.shift(DateTime.utc_now(), minute: -30)

      assert ZpoolDegraded.findings_for(fact([pool(%{"health" => "DEGRADED"})], collected_at: old)) != []

      # (findings_for is the pure core; evaluate/0 applies the freshness filter.)
    end

    test "a fact with no pools reports nothing" do
      assert ZpoolDegraded.findings_for(fact([])) == []
      assert ZpoolDegraded.findings_for(fact(nil)) == []
    end
  end
end
