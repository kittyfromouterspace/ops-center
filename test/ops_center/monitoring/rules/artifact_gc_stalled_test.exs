defmodule OpsCenter.Monitoring.Rules.ArtifactGcStalledTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.ArtifactGcStalled

  # B-112: the canary for ArtifactGc silently not deleting (the 2026-06-07
  # disk saturation that ran for weeks because GC "completed" green while
  # deleting nothing). findings/2 is the pure core; evaluate/0 wraps it
  # around a raw count query (untested here — no DB).

  describe "findings/2" do
    test "no findings when nothing is stuck" do
      assert ArtifactGcStalled.findings(0, 0) == []
    end

    test "negative/garbage count is treated as no findings" do
      assert ArtifactGcStalled.findings(-1, 999_999) == []
    end

    test "emits one fleet-scoped warning when artifacts are stuck past 2x grace" do
      # 5 stuck, oldest 3 days (259200s)
      assert [%Finding{} = f] = ArtifactGcStalled.findings(5, 259_200)

      assert f.rule_module == ArtifactGcStalled
      assert f.scope_key == "artifact_gc"
      assert f.severity == :warning
      assert f.message =~ "5 artifact(s) stuck :gc_eligible"
      assert f.message =~ "3.0d"
      assert f.metadata["stuck_count"] == 5
      assert f.metadata["oldest_age_days"] == 3.0
      assert f.metadata["stalled_after_hours"] == 48
      assert f.metadata["recommended_action"] =~ "deferring row"
    end

    test "single stuck row still fires" do
      assert [%Finding{metadata: %{"stuck_count" => 1}}] =
               ArtifactGcStalled.findings(1, 200_000)
    end
  end

  describe "rule wiring" do
    test "routes :notify, ships in shadow with a flip date, points at its runbook" do
      assert ArtifactGcStalled.route() == :notify
      assert ArtifactGcStalled.shadow_until() == ~U[2026-06-15 00:00:00Z]
      assert ArtifactGcStalled.runbook_path() == "artifact-gc-stalled.md"
      assert is_binary(ArtifactGcStalled.remediation_hint())
    end
  end
end
