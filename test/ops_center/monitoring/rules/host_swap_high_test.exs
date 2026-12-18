defmodule OpsCenter.Monitoring.Rules.HostSwapHighTest do
  @moduledoc """
  Pure-core coverage. After B-1044 there is exactly ONE arm: swap ≥ 90% AND host
  RAM ≥ 90%. The growth/`:climbing` arm is gone because it fired on deploy churn
  and asserted "active memory pressure" on healthy hosts.

  The two regression tests below are the real 2026-08-10 firings, kept as data
  rather than prose — they are what "every agent finds the same thing" looked
  like from inside the rule.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.HostSwapHigh

  defp metric(server_id, value, recorded_at) do
    %{server_id: server_id, value: value, recorded_at: recorded_at, metric_type: :swap}
  end

  defp servers do
    %{
      "s4-id" => %{id: "s4-id", name: "server4"},
      "s5-id" => %{id: "s5-id", name: "server5"}
    }
  end

  defp now, do: DateTime.utc_now()
  defp ago(s), do: DateTime.shift(DateTime.utc_now(), second: -s)

  describe "B-1044 regressions — the firings that trained everyone to be wrong" do
    test "server4 2026-08-10 08:57: 100% swap +10.2pp during a fusebox deploy, RAM 65%" do
      metrics = [metric("s4-id", 89.8, ago(900)), metric("s4-id", 100.0, now())]
      assert HostSwapHigh.findings_from(metrics, %{"s4-id" => 65.0}, servers()) == []
    end

    test "server5 2026-08-10 10:07: 94.1% swap +14.0pp during an ops_center deploy, RAM 64.2%" do
      metrics = [metric("s5-id", 80.1, ago(900)), metric("s5-id", 94.1, now())]
      assert HostSwapHigh.findings_from(metrics, %{"s5-id" => 64.2}, servers()) == []
    end

    test "even a violent ramp is silent while RAM has headroom — zram absorbing cold pages" do
      metrics = [metric("s4-id", 40.0, ago(900)), metric("s4-id", 100.0, now())]
      assert HostSwapHigh.findings_from(metrics, %{"s4-id" => 70.0}, servers()) == []
    end
  end

  test "parked-flat high swap with RAM headroom → no finding (the server4/5 baseline)" do
    metrics = [metric("s4-id", 99.0, ago(900)), metric("s4-id", 99.6, now())]
    assert HostSwapHigh.findings_from(metrics, %{"s4-id" => 51.0}, servers()) == []
  end

  test "swap AND RAM both exhausted → the one finding this rule still makes" do
    metrics = [metric("s5-id", 99.5, ago(900)), metric("s5-id", 99.9, now())]

    assert [f] = HostSwapHigh.findings_from(metrics, %{"s5-id" => 94.0}, servers())
    assert f.scope_key == "server5"
    assert f.severity == :warning
    assert f.metadata["trigger"] == "ram_exhausted"
    assert f.metadata["swap_device"] == "zram"
  end

  test "the message names zram and refuses the old 'active memory pressure' claim" do
    metrics = [metric("s5-id", 99.9, now())]
    assert [f] = HostSwapHigh.findings_from(metrics, %{"s5-id" => 96.0}, servers())

    assert f.message =~ "zram"
    assert f.message =~ "both exhausted"
    assert f.message =~ "VmOomKilled"
    refute f.message =~ "active memory pressure"
    refute f.message =~ "climbing"
  end

  test "swap below the occupancy floor → no finding, even with RAM exhausted" do
    metrics = [metric("s4-id", 85.0, now())]
    assert HostSwapHigh.findings_from(metrics, %{"s4-id" => 95.0}, servers()) == []
  end

  test "missing host-mem sample → no finding (unknown is never treated as exhausted)" do
    metrics = [metric("s4-id", 99.0, now())]
    assert HostSwapHigh.findings_from(metrics, %{}, servers()) == []
  end

  test "notify tier, not a page — the page now belongs to VmOomKilled" do
    assert HostSwapHigh.route() == :notify
    assert OpsCenter.Monitoring.Rules.VmOomKilled.route() == :page
  end

  test "an unknown server_id still produces a scoped finding" do
    metrics = [metric("ghost", 95.0, now())]

    assert [f] = HostSwapHigh.findings_from(metrics, %{"ghost" => 95.0}, %{})
    assert f.scope_key =~ "unknown-ghost"
  end

  test "no swap metrics → no findings" do
    assert HostSwapHigh.findings_from([], %{}, %{}) == []
  end
end
