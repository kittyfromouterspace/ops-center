defmodule OpsCenter.Monitoring.Rules.DiskHighTest do
  @moduledoc """
  B-447 regression coverage for the pure core: the query now returns only
  fresh, breaching `:disk` rows (the filtering moved into the DB after the
  unbounded full-table read hung MonitoringTick); `findings_from/2` turns
  the latest breaching row per server into one finding.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.DiskHigh

  defp metric(server_id, value, recorded_at) do
    %{server_id: server_id, value: value, recorded_at: recorded_at, metric_type: :disk}
  end

  test "one finding per server, from the latest breaching row" do
    now = DateTime.utc_now()
    earlier = DateTime.shift(now, minute: -1)

    metrics = [
      metric("s4-id", 96.0, earlier),
      metric("s4-id", 97.5, now),
      metric("s5-id", 98.2, now)
    ]

    servers = %{
      "s4-id" => %{id: "s4-id", name: "server4"},
      "s5-id" => %{id: "s5-id", name: "server5"}
    }

    findings = DiskHigh.findings_from(metrics, servers)

    assert length(findings) == 2

    s4 = Enum.find(findings, &(&1.scope_key == "server4"))
    assert s4.severity == :critical
    assert s4.message =~ "97.5%"
    assert s4.metadata["disk_percent"] == 97.5
  end

  test "an unknown server_id still produces a scoped finding instead of crashing" do
    findings = DiskHigh.findings_from([metric("ghost", 99.0, DateTime.utc_now())], %{})

    assert [f] = findings
    assert f.scope_key =~ "unknown-ghost"
  end

  test "no breaching metrics → no findings" do
    assert DiskHigh.findings_from([], %{}) == []
  end
end
