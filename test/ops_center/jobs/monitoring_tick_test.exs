defmodule OpsCenter.Jobs.MonitoringTickTest do
  use ExUnit.Case, async: false

  alias OpsCenter.Jobs.MonitoringTick

  describe "timeout/1 (B-511)" do
    setup do
      prev = Application.get_env(:ops_center, :monitoring_tick_timeout_ms)

      on_exit(fn ->
        if prev do
          Application.put_env(:ops_center, :monitoring_tick_timeout_ms, prev)
        else
          Application.delete_env(:ops_center, :monitoring_tick_timeout_ms)
        end
      end)

      :ok
    end

    test "defaults to 45s — bounds a wedged tick below the 60s cron cadence" do
      Application.delete_env(:ops_center, :monitoring_tick_timeout_ms)

      timeout = MonitoringTick.timeout(%Oban.Job{})
      assert timeout == 45_000
      # must stay under the 1-minute cron cadence so ticks can't pile up, and
      # above the 15s per-rule evaluate budget so healthy ticks aren't killed.
      assert timeout < 60_000
      assert timeout > 15_000
    end

    test "is runtime-configurable via :monitoring_tick_timeout_ms" do
      Application.put_env(:ops_center, :monitoring_tick_timeout_ms, 30_000)
      assert MonitoringTick.timeout(%Oban.Job{}) == 30_000
    end
  end

  describe "B-831 — the tick must not be gated on leadership" do
    test "perform/1 does not consult leader? as a precondition for working" do
      # Exclusivity comes from Oban: Cron inserts on the peer leader and Oban
      # guarantees exactly one execution of that job cluster-wide. A second
      # leader check inside perform/1 adds nothing and removes coverage — when
      # the standby won the dequeue race the tick returned :ok having evaluated
      # nothing, which measurement showed happening most minutes (five of six
      # consecutive ticks completing in ~8ms).
      #
      # Asserted against the source because the failure is an ABSENCE of work,
      # which a passing :ok return cannot distinguish from success — that is
      # precisely what made it invisible for so long.
      source = File.read!("lib/ops_center/jobs/monitoring_tick.ex")

      refute source =~ ~r/if\s+OpsCenter\.Monitoring\.LeaderElection\.leader\?\(\)\s+do/,
             """
             MonitoringTick is gated on leader?() again.

             That guard does not provide exclusivity — Oban already does — and it
             silently drops most ticks when the standby node dequeues the job.
             See B-831; leadership may be logged but must not veto the work.
             """
    end

    test "leadership is still observed, so an off-leader tick remains visible" do
      source = File.read!("lib/ops_center/jobs/monitoring_tick.ex")

      assert source =~ "LeaderElection.leader?()",
             "leadership should still be read for logging, just not used as a gate"
    end
  end
end
