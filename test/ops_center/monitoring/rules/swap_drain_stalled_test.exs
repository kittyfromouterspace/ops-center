defmodule OpsCenter.Monitoring.Rules.SwapDrainStalledTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.SwapDrainStalled, as: Rule

  defp secs_ago(n), do: DateTime.shift(DateTime.utc_now(), second: -n)

  defp attempt(attrs) do
    Map.merge(
      %{
        project_id: "proj-1",
        server_id: "srv-1",
        placement_name: "compute",
        phase: :swap_drain,
        target_version: "9ffe21330efa",
        previous_version: "f4300941b9a2",
        last_phase_at: secs_ago(1200),
        ended_at: nil
      },
      Map.new(attrs)
    )
  end

  describe "finding_for/1" do
    test "flags a swap that has held the outgoing VM past the warn threshold" do
      assert [finding] = Rule.finding_for(attempt([]))

      assert finding.severity == :warning
      assert finding.metadata["held_seconds"] == 1200
      assert finding.metadata["placement"] == "compute"
      assert finding.scope_key == "proj-1/srv-1/compute"
      assert finding.message =~ "both VMs are running"
    end

    test "quiet for a drain that is merely in progress" do
      # @swap_drain_seconds in the reconciler is 15s; a normal drain settles well
      # inside a minute. Alerting there would fire on every deploy.
      assert Rule.finding_for(attempt(last_phase_at: secs_ago(30))) == []
      assert Rule.finding_for(attempt(last_phase_at: secs_ago(599))) == []
    end

    test "escalates to critical as the force-reap approaches" do
      # Past 75% of max_drain (default 3600s) the reconciler is about to
      # force-reap and interrupt whatever the guest was protecting.
      assert [%{severity: :critical}] = Rule.finding_for(attempt(last_phase_at: secs_ago(2800)))
    end

    test "ignores a CLOSED attempt however long its last phase was" do
      # A finished swap is history, not a live hold.
      assert Rule.finding_for(attempt(ended_at: DateTime.utc_now(), last_phase_at: secs_ago(5000))) == []
    end

    test "only matches the :swap_drain phase" do
      # :swap_wait_idle is a DECISION, not a stored phase — the reconciler holds
      # the phase column at :swap_drain throughout. A rule keyed on the decision
      # name would silently never fire, which is the failure this test guards.
      for phase <- [:swap_start_new, :swap_health_check_new, :swap_wait_haproxy, :swap_reap_old] do
        assert Rule.finding_for(attempt(phase: phase)) == [],
               "phase #{phase} is not a drain hold"
      end

      assert [_] = Rule.finding_for(attempt(phase: :swap_drain))
    end

    test "accepts a string phase (JSON round-trip)" do
      assert [_] = Rule.finding_for(attempt(phase: "swap_drain"))
    end

    test "a missing last_phase_at is not a finding" do
      # Nothing to measure. Guessing would produce a permanent false alert on a
      # row that predates the column.
      assert Rule.finding_for(attempt(last_phase_at: nil)) == []
    end

    test "carries both versions so the operator can name the VM to stop" do
      [finding] = Rule.finding_for(attempt([]))

      assert finding.metadata["previous_version"] == "f4300941b9a2"
      assert finding.metadata["target_version"] == "9ffe21330efa"
    end

    test "falls back to a default placement label" do
      [finding] = Rule.finding_for(attempt(placement_name: nil))
      assert finding.scope_key == "proj-1/srv-1/default"
    end
  end

  describe "routing" do
    test "notify tier — a long drain can be legitimate" do
      assert Rule.route() == :notify
    end

    test "the remediation warns against recycle_vm for co-located placements" do
      hint = Rule.remediation_hint()
      assert hint =~ "fusebox-ctl stop"
      assert hint =~ "NOT recycle_vm"
      assert hint =~ "drain_safe"
    end
  end
end
