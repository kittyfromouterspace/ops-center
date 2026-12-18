defmodule OpsCenter.Infrastructure.PostgresMonitorLagTest do
  # 2026-10-25: `now() - replay_lag` reported ~56 years of lag once the
  # pg_read_all_stats grant made the interval columns visible. The expression
  # must read an interval as its own length in seconds.
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Infrastructure.PostgresMonitor
  alias OpsCenter.Repo

  defp lag_for(interval) do
    sql =
      "SELECT #{PostgresMonitor.replay_lag_seconds_sql()} FROM (SELECT $1::text::interval AS replay_lag) t"

    {:ok, %{rows: [[v]]}} = Repo.query(sql, [interval])
    v
  end

  test "a caught-up replica reads 0 seconds, not the epoch" do
    assert lag_for("00:00:00.039341") == 0
  end

  test "a lagging replica reads its lag in seconds" do
    assert lag_for("00:01:30") == 90
  end
end
