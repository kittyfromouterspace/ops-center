defmodule OpsCenter.Monitoring.Rules.SidecarVolumeCorruptTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.SidecarVolumeCorrupt, as: Rule

  defp fact(volumes, opts \\ []) do
    %{
      server_name: Keyword.get(opts, :server, "server4"),
      collected_at: Keyword.get(opts, :at, DateTime.utc_now()),
      volumes: volumes
    }
  end

  # Host facts round-trip through JSON, so production keys are strings.
  defp vol(attrs), do: Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

  describe "findings_for/1" do
    test "quiet when every volume is healthy" do
      volumes = [
        vol(
          device: "/dev/zvol/rpool/scratch/example_app_ingest",
          state: "clean",
          error_count: 0,
          healthy?: true
        ),
        vol(
          device: "/dev/zvol/rpool/scratch/example_app_build",
          state: "clean",
          error_count: 0,
          healthy?: true
        )
      ]

      assert Rule.findings_for(fact(volumes)) == []
    end

    test "quiet when a host reports no volumes at all" do
      assert Rule.findings_for(fact([])) == []
      assert Rule.findings_for(%{server_name: "server4", collected_at: DateTime.utc_now()}) == []
    end

    test "flags a volume with recorded errors, critically" do
      volumes = [
        vol(
          device: "/dev/zvol/rpool/scratch/example_app_ingest",
          state: "clean with errors",
          error_count: 5012,
          healthy?: false
        )
      ]

      assert [finding] = Rule.findings_for(fact(volumes))
      assert finding.severity == :critical
      assert finding.metadata["error_count"] == 5012
      assert finding.metadata["device"] =~ "example_app_ingest"
      assert finding.scope_key == "/dev/zvol/rpool/scratch/example_app_ingest/server4"
    end

    test "'clean with errors' is NOT healthy — the exact wording that hid this" do
      # A volume that unmounted cleanly still carries its recorded corruption.
      # Matching on the word "clean" would report it healthy.
      volumes = [
        vol(device: "/dev/zvol/rpool/scratch/x", state: "clean with errors", error_count: 14)
      ]

      assert [_] = Rule.findings_for(fact(volumes))
    end

    test "derives unhealthy from a non-zero count when healthy? is absent" do
      # A fusebox predating the healthy? field must still alert, not pass quietly.
      volumes = [vol(device: "/dev/zvol/rpool/scratch/x", state: "clean", error_count: 3)]

      assert [finding] = Rule.findings_for(fact(volumes))
      assert finding.metadata["error_count"] == 3
    end

    test "derives unhealthy from a 'not clean' state when healthy? is absent" do
      volumes = [vol(device: "/dev/zvol/rpool/scratch/x", state: "not clean")]

      assert [_] = Rule.findings_for(fact(volumes))
    end

    test "an unreadable superblock (no state) is not treated as corruption" do
      # A device that vanished is FuseboxHostHealth's problem. Alerting here
      # would make every non-ext4 zvol permanently amber.
      volumes = [vol(device: "/dev/zvol/rpool/scratch/x")]

      assert Rule.findings_for(fact(volumes)) == []
    end

    test "an explicit healthy? true wins over a stale-looking state string" do
      volumes = [
        vol(device: "/dev/zvol/rpool/scratch/x", state: "clean", error_count: 0, healthy?: true)
      ]

      assert Rule.findings_for(fact(volumes)) == []
    end

    test "flags each bad volume independently, scoped per device+server" do
      volumes = [
        vol(
          device: "/dev/zvol/rpool/scratch/a",
          state: "clean with errors",
          error_count: 1,
          healthy?: false
        ),
        vol(device: "/dev/zvol/rpool/scratch/b", state: "clean", error_count: 0, healthy?: true),
        vol(
          device: "/dev/zvol/rpool/scratch/c",
          state: "not clean",
          error_count: 9,
          healthy?: false
        )
      ]

      findings = Rule.findings_for(fact(volumes, server: "server6"))

      assert length(findings) == 2

      assert findings |> Enum.map(& &1.scope_key) |> Enum.sort() == [
               "/dev/zvol/rpool/scratch/a/server6",
               "/dev/zvol/rpool/scratch/c/server6"
             ]
    end

    test "atom-keyed volumes work too (hand-built facts in tests)" do
      volumes = [
        %{
          device: "/dev/zvol/rpool/scratch/x",
          state: "clean with errors",
          error_count: 2,
          healthy?: false
        }
      ]

      assert [_] = Rule.findings_for(fact(volumes))
    end
  end

  describe "routing" do
    test "notify tier — needs a human with host access, not a page" do
      assert Rule.route() == :notify
    end

    test "the remediation names the co-mount recurrence, not just the repair" do
      # Repairing without landing the placement-aware fix means the next deploy
      # re-corrupts it — which is what happened on 2026-08-01/02.
      hint = Rule.remediation_hint()
      assert hint =~ "e2fsck"
      assert hint =~ "B-872"
      assert hint =~ "co-mounting"
    end
  end
end
