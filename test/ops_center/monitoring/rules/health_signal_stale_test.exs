defmodule OpsCenter.Monitoring.Rules.HealthSignalStaleTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.HealthSignalStale

  @project %{id: "p1", slug: "blog"}

  describe "findings/3" do
    test "fires :notify when a serving project's check is stale (>15 min)" do
      stale = DateTime.shift(DateTime.utc_now(), minute: -20)

      assert [finding] =
               HealthSignalStale.findings(
                 [@project],
                 %{"p1" => %{checked_at: stale}},
                 DateTime.utc_now()
               )

      assert finding.scope_key == "blog"
      assert finding.severity == :warning
      assert finding.message =~ "/health signal is STALE"
      assert finding.metadata["stale_minutes"] >= 15
    end

    test "quiet when the check is fresh" do
      assert [] =
               HealthSignalStale.findings(
                 [@project],
                 %{"p1" => %{checked_at: DateTime.utc_now()}},
                 DateTime.utc_now()
               )
    end

    test "quiet when there is no check row (never probed — not 'went stale')" do
      assert [] = HealthSignalStale.findings([@project], %{}, DateTime.utc_now())
    end

    test "quiet just under the staleness window" do
      almost = DateTime.shift(DateTime.utc_now(), second: -800)

      assert [] =
               HealthSignalStale.findings(
                 [@project],
                 %{"p1" => %{checked_at: almost}},
                 DateTime.utc_now()
               )
    end
  end

  describe "rule wiring" do
    test "ships notify-tier, shadow until a flip date, runbook present" do
      assert HealthSignalStale.route() == :notify
      assert %DateTime{} = HealthSignalStale.shadow_until()
      assert HealthSignalStale.runbook_path() == "health-signal-stale.md"
    end
  end
end
