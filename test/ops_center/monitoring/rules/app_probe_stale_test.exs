defmodule OpsCenter.Monitoring.Rules.AppProbeStaleTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.AppProbeStale

  @now ~U[2026-10-01 12:00:00Z]
  @servers %{"s6" => "server6", "s4" => "server4"}

  defp replica(server_id, vm, probe_age_s, opts \\ []) do
    %{
      server_id: server_id,
      vm_name: vm,
      placement_name: "default",
      observed_ip: Keyword.get(opts, :ip, "172.20.6.25"),
      last_heartbeat_at: DateTime.shift(@now, second: -Keyword.get(opts, :pump_age_s, 20)),
      app_probe_at: probe_age_s && DateTime.shift(@now, second: -probe_age_s)
    }
  end

  test "a frozen probe clock on a heartbeating host is one finding per host (B-1550)" do
    replicas = [
      replica("s6", "build-agent-f766", 40 * 86_400),
      replica("s6", "example-app-compute-222c", 16 * 86_400),
      replica("s4", "blog-9677", 30)
    ]

    assert [f] = AppProbeStale.findings(replicas, @servers, @now)
    assert f.scope_key == "app-probe/server6"
    assert f.metadata["vm_names"] == ["build-agent-f766", "example-app-compute-222c"]
    assert f.message =~ "960h ago"
  end

  test "fresh readings, never-probed, IP-less or silent hosts are not this rule's business" do
    replicas = [
      replica("s4", "fresh", 30),
      replica("s4", "never-probed", nil),
      replica("s4", "no-ip", 7200, ip: nil),
      replica("s4", "host-silent", 7200, pump_age_s: 3600)
    ]

    assert [] = AppProbeStale.findings(replicas, @servers, @now)
  end

  test "is registered with the monitoring registry" do
    assert AppProbeStale in OpsCenter.Monitoring.Registry.rules()
  end
end
