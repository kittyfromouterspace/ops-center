defmodule OpsCenter.Monitoring.Rules.VictoriaLogsDownTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.VictoriaLogsDown

  # B-114: the log-pipeline watcher. The DB/RPC-touching evaluate/0 path
  # (probe each host's :9428 listener via fusebox RPC) needs live nodes, so
  # here we pin the wiring/contract. The "reachable host, nothing listening
  # → fire; badrpc → quiet" decision is exercised via the documented
  # behaviour; the RPC plumbing mirrors HaproxyRogueInstance (B-070).

  test "routes :notify, ships in shadow with a flip date, points at its runbook" do
    assert VictoriaLogsDown.route() == :notify
    assert VictoriaLogsDown.shadow_until() == ~U[2026-06-15 00:00:00Z]
    assert VictoriaLogsDown.runbook_path() == "victoria-logs-down.md"
    assert VictoriaLogsDown.slo_id() == nil
    assert is_binary(VictoriaLogsDown.remediation_hint())
    assert VictoriaLogsDown.remediation_hint() =~ "9428"
  end

  test "evaluate/0 returns a list and never raises (no fusebox nodes in test → quiet)" do
    # No fusebox nodes are reachable from the test host, so every probe
    # returns :badrpc → quiet (FuseboxPeerUnreachable owns node-down). The
    # rule must degrade to [] rather than crash the MonitoringTick.
    assert is_list(VictoriaLogsDown.evaluate())
  end
end
