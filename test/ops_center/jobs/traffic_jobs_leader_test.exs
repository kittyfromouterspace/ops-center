defmodule OpsCenter.Jobs.TrafficJobsLeaderTest do
  @moduledoc """
  The traffic workers must do their work on whichever node executes them.
  Oban's Cron plugin inserts each job once and `unique` dedupes; a
  `leader?()` gate at execution time turned every pass that landed on the
  follower into a silent no-op (2026-11-29: the 5-minute rollup stopped at
  23:35, hourly folds went stale, and the app-metrics daily fold never ran).
  In tests no node is the Oban leader, which is exactly the follower's view.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.AppMetrics
  alias OpsCenter.Jobs.TrafficMaintenance

  test "this node is not the leader, as on the follower" do
    refute OpsCenter.Monitoring.LeaderElection.leader?()
  end

  test "maintenance runs off the leader: today's app metrics are folded" do
    slug = "tj-#{System.unique_integer([:positive])}"
    now = DateTime.utc_now()

    payload =
      OpsCenter.Runtime.Metrics.build_payload(
        [%{name: "users_total", kind: :gauge, value: 9}],
        now
      )

    {:ok, _} = AppMetrics.record({slug, "server4", ""}, payload, now)

    assert :ok = TrafficMaintenance.perform(%Oban.Job{args: %{}})

    today = DateTime.to_date(now)
    assert [%{name: "users_total", value: 9.0}] = AppMetrics.daily(slug, today, today)
  end
end
