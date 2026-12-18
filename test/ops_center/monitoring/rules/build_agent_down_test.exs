defmodule OpsCenter.Monitoring.Rules.BuildAgentDownTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.BuildAgentDown

  @now ~U[2026-06-04 12:00:00Z]

  # `findings/4` is pure — feed it the cluster status, plain build_queue row
  # shapes, the host-truth liveness flag, and a reference time without touching
  # the DB or a cluster.
  defp queued(id, age_s), do: %{id: id, status: :queued, inserted_at: DateTime.shift(@now, second: -age_s)}

  describe "findings/4 — cluster membership signal" do
    test "fires when build_agent is absent from the cluster AND host-truth says it's gone" do
      assert [%Finding{} = f] = BuildAgentDown.findings(:absent, [], false, @now)
      assert f.scope_key == "build_agent"
      assert f.severity == :warning
      assert f.message =~ "absent from the fusebox cluster"
      assert f.metadata["cluster_membership"] == "absent"
      assert f.metadata["host_alive"] == false
    end

    test "does not fire when build_agent is present and the queue is clean" do
      assert [] = BuildAgentDown.findings(:present, [], true, @now)
    end

    test "stays quiet when membership is unknown (fusebox unreachable — not our page)" do
      assert [] = BuildAgentDown.findings(:unknown, [], false, @now)
    end
  end

  describe "findings/4 — B-133 host-truth gate" do
    test "absent-from-cluster is SUPPRESSED when host-truth says the VM is alive (reconnect lag)" do
      assert [] = BuildAgentDown.findings(:absent, [], true, @now)
    end

    test "host-alive suppresses ONLY the cluster reason — a stale queue still fires" do
      assert [%Finding{} = f] = BuildAgentDown.findings(:absent, [queued("q1", 400)], true, @now)
      refute f.message =~ "absent from the fusebox cluster"
      assert f.message =~ "unclaimed"
      assert f.metadata["host_alive"] == true
    end
  end

  describe "findings/4 — queue staleness signal" do
    test "fires when a :queued row is older than the threshold" do
      assert [%Finding{} = f] = BuildAgentDown.findings(:present, [queued("q1", 400)], true, @now)
      assert f.message =~ "unclaimed"
      assert f.metadata["stale_queued_count"] == 1
      assert f.metadata["stale_queued_ids"] == ["q1"]
    end

    test "does not fire on a fresh :queued row" do
      assert [] = BuildAgentDown.findings(:present, [queued("q1", 10)], true, @now)
    end

    test "ignores non-:queued rows (e.g. :building is StaleBuildReaper's job)" do
      building = %{id: "b1", status: :building, inserted_at: DateTime.shift(@now, second: -999)}
      assert [] = BuildAgentDown.findings(:present, [building], true, @now)
    end

    test "reports the oldest stale row's age and counts all stale rows" do
      rows = [queued("q1", 400), queued("q2", 800), queued("q3", 30)]
      assert [%Finding{} = f] = BuildAgentDown.findings(:present, rows, true, @now)
      assert f.metadata["stale_queued_count"] == 2
      assert f.message =~ "oldest 800s"
    end
  end

  describe "findings/4 — both signals" do
    test "a single finding enumerates every tripped reason (absent + stale, host gone)" do
      assert [%Finding{} = f] = BuildAgentDown.findings(:absent, [queued("q1", 400)], false, @now)
      assert f.message =~ "absent from the fusebox cluster"
      assert f.message =~ "unclaimed"
      assert f.metadata["cluster_membership"] == "absent"
      assert f.metadata["stale_queued_count"] == 1
    end
  end
end
