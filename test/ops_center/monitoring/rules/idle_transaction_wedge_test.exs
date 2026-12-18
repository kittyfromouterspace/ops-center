defmodule OpsCenter.Monitoring.Rules.IdleTransactionWedgeTest do
  @moduledoc """
  B-849 — a long-open transaction with sessions queued behind it.

  The 2026-07-30 incident had two properties this rule has to respect: the
  interesting signal is the QUEUE (one straggler is not an outage), and severity
  has to reach `:critical` well before the 28 minutes it actually took to find.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.IdleTransactionWedge

  defp finding(holders, waiters, age), do: IdleTransactionWedge.findings("ops_center", holders, waiters, age)

  describe "thresholds" do
    test "a transaction open for under two minutes is silent" do
      assert finding(1, 4, 119) == []
    end

    test "a lone straggler with nothing behind it warns rather than pages" do
      assert [%{severity: :warning}] = finding(1, 0, 150)
    end

    test "a queue is critical immediately, not after it has cost 28 minutes" do
      assert [%{severity: :critical}] = finding(1, 2, 150)
    end

    test "one holder alone becomes critical once it is old enough to have queued work" do
      assert [%{severity: :critical}] = finding(1, 0, 600)
    end
  end

  describe "the finding" do
    test "names the database, both session classes, and the age" do
      [f] = finding(1, 22, 1614)

      assert f.metadata["database"] == "ops_center"
      assert f.metadata["idle_in_transaction"] == 1
      assert f.metadata["blocked_on_lock"] == 22
      assert f.metadata["oldest_age_s"] == 1614
      assert f.message =~ "22 blocked"
      assert f.message =~ "1614s"
    end

    test "the recommended action says to clear the COHORT, not the head" do
      # Terminating one at a time re-wedges at the new head — the single most
      # expensive thing to rediscover under pressure.
      [f] = finding(1, 22, 1614)

      assert f.metadata["recommended_action"] =~ "WHOLE cohort"
    end

    test "scopes per database so two wedged databases do not collapse into one alert" do
      [a] = IdleTransactionWedge.findings("ops_center", 1, 3, 300)
      [b] = IdleTransactionWedge.findings("example_app", 1, 3, 300)

      assert a.scope_key != b.scope_key
    end
  end
end
