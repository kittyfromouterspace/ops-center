defmodule OpsCenter.Monitoring.Rules.HostStoragePressureTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.HostStoragePressure, as: Rule

  @gib 1024 * 1024 * 1024

  defp hf(attrs) do
    Map.merge(
      %{
        server_name: "server4",
        meili_mount_pct: 40,
        worst_pool_cap_pct: 50,
        meili_usedbysnapshots_bytes: 10 * @gib,
        meili_snapshot_count: 1,
        collected_at: DateTime.utc_now()
      },
      Map.new(attrs)
    )
  end

  describe "finding_for/1 (pure decision core)" do
    test "quiet when everything is under threshold" do
      assert Rule.finding_for(hf([])) == []
    end

    test "nil scalars never breach" do
      assert Rule.finding_for(
               hf(
                 meili_mount_pct: nil,
                 worst_pool_cap_pct: nil,
                 meili_usedbysnapshots_bytes: nil
               )
             ) == []
    end

    test "meili mount ≥90 warns, ≥97 is critical" do
      assert [%{severity: :warning, scope_key: "server4"} = f] =
               Rule.finding_for(hf(meili_mount_pct: 92))

      assert f.message =~ "meili mount 92%"
      assert f.metadata["meili_mount_pct"] == 92

      assert [%{severity: :critical}] = Rule.finding_for(hf(meili_mount_pct: 98))
    end

    test "worst pool ≥90 warns, ≥95 is critical" do
      assert [%{severity: :warning}] = Rule.finding_for(hf(worst_pool_cap_pct: 90))
      assert [%{severity: :critical}] = Rule.finding_for(hf(worst_pool_cap_pct: 96))
    end

    test "snapshot bloat ≥150 GiB warns when the pool is also filling" do
      assert [%{severity: :warning} = f] =
               Rule.finding_for(hf(meili_usedbysnapshots_bytes: 215 * @gib, worst_pool_cap_pct: 69))

      assert f.message =~ "snapshots"
      assert f.metadata["breaches"] == ["snapshot_bloat"]
    end

    test "a 50 GiB kept base (healthy) does NOT trip snapshot bloat" do
      assert Rule.finding_for(hf(meili_usedbysnapshots_bytes: 50 * @gib)) == []
    end

    test "B-860: bloat on a ROOMY pool is not pressure — bytes without headroom is not a fault" do
      # Measured on server7, 2026-07-31 09:00: 165 GiB of legitimate rollback
      # bases at 43% cap with 638 GB free. The old absolute-only threshold
      # warned hourly about a host in no danger.
      assert Rule.finding_for(hf(meili_usedbysnapshots_bytes: 165 * @gib, worst_pool_cap_pct: 43)) ==
               []
    end

    test "B-860: the SAME byte count IS pressure once the pool is consumed" do
      # Same host four hours earlier: 69% cap, genuinely wedged.
      assert [%{severity: :warning} = f] =
               Rule.finding_for(hf(meili_usedbysnapshots_bytes: 165 * @gib, worst_pool_cap_pct: 69))

      assert f.message =~ "pool at 69%"
      # The message must point at the receiver, not invite destroying a base the
      # receiver is still pinned on.
      assert f.message =~ "RECEIVER"
    end

    test "bloat with a nil pool capacity does not fire (no headroom known)" do
      assert Rule.finding_for(hf(meili_usedbysnapshots_bytes: 215 * @gib, worst_pool_cap_pct: nil)) == []
    end

    test "multiple breaches → one finding, severity critical if any is critical" do
      assert [%{severity: :critical} = f] =
               Rule.finding_for(hf(meili_mount_pct: 98, worst_pool_cap_pct: 91))

      assert Enum.sort(f.metadata["breaches"]) == ["meili_full", "pool_full"]
    end
  end

  describe "B-822: generic mounts — the only disk signal a non-Firecracker host has" do
    # server3 as it actually reports: a db_voter with a PG replica, a raft vote
    # and every offsite Tarsnap archive. No ZFS (pools: [], so worst_pool_cap_pct
    # is nil), no Meili (meili_mount_pct nil). Before this breach existed the rule
    # returned [] for it unconditionally — and DiskHigh cannot see it either,
    # because that reads Metric rows written by the fusebox heartbeat and this
    # host runs no fusebox.
    defp voter(pct) do
      hf(
        server_name: "server3",
        meili_mount_pct: nil,
        worst_pool_cap_pct: nil,
        meili_usedbysnapshots_bytes: nil,
        mounts: [%{"mount" => "/", "pct" => pct, "avail_bytes" => 15_039_721_472}]
      )
    end

    test "a filling rootfs on a host with no ZFS and no Meili now alerts" do
      assert [%{severity: :warning, scope_key: "server3"} = f] = Rule.finding_for(voter(91))

      assert f.message =~ "mount / 91%"
      assert f.metadata["breaches"] == ["mount_full"]
    end

    test "critical past 95" do
      assert [%{severity: :critical}] = Rule.finding_for(voter(96))
    end

    test "server3's CURRENT 61% is quiet — this must not fire on the healthy state" do
      assert Rule.finding_for(voter(61)) == []
    end

    test "the meili mount is excluded — it has its own, earlier thresholds" do
      # A ZFS host reports both; counting the meili filesystem twice would
      # double-report it, once at 90/97 and again at 90/95.
      hf =
        hf(
          meili_mount_pct: 92,
          mounts: [
            %{"mount" => "/", "pct" => 2},
            %{"mount" => "/var/lib/meilisearch", "pct" => 92}
          ]
        )

      assert [f] = Rule.finding_for(hf)
      assert f.metadata["breaches"] == ["meili_full"]
      refute f.message =~ "mount /var/lib/meilisearch"
    end

    test "several breaching mounts each get their own breach" do
      hf =
        hf(
          mounts: [
            %{"mount" => "/", "pct" => 93},
            %{"mount" => "/var/backups", "pct" => 97}
          ]
        )

      assert [f] = Rule.finding_for(hf)
      assert f.severity == :critical
      assert Enum.count(f.metadata["breaches"], &(&1 == "mount_full")) == 2
    end

    test "a healthy ZFS host's rootfs at 1-3% stays silent" do
      assert Rule.finding_for(hf(mounts: [%{"mount" => "/", "pct" => 2}])) == []
    end

    test "absent, empty or malformed mounts never breach" do
      assert Rule.finding_for(hf(mounts: nil)) == []
      assert Rule.finding_for(hf(mounts: [])) == []
      assert Rule.finding_for(hf(mounts: [%{"mount" => "/", "pct" => nil}])) == []
    end
  end

  describe "rule metadata" do
    test "notify route, runbook, shadow window, slo" do
      assert Rule.route() == :notify
      assert Rule.runbook_path() == "host-storage-pressure.md"
      assert Rule.slo_id() == "F"
      assert %DateTime{} = Rule.shadow_until()
    end
  end
end
