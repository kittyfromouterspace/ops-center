defmodule OpsCenter.LogAnalysis.Rules.NxdomainSpikeTest do
  @moduledoc """
  B-5119: nxdomain lines concentrated on ONE physical host (across services)
  fire one host-scoped finding; scattered per-service failures do not.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.LogAnalysis.Rules.NxdomainSpike

  @smap %{"172.20.1" => "host-a", "172.20.2" => "host-b"}

  # Every app line reaches VictoriaLogs twice: from the app shipper with the
  # node form (`example_app@172.20.1.41`) and via host syslog with the bare
  # IP. The rule dedupes on (time, service, msg), so pairs must share all
  # three — the index suffix makes each pair's msg unique vs other pairs.
  defp lines(service, vm_host, class, n) do
    t = DateTime.utc_now() |> DateTime.shift(second: -30) |> DateTime.to_iso8601()
    ip = vm_host |> String.split("@") |> List.last()
    word = if class == :servfail, do: "SERVFAIL", else: ":nxdomain"

    for i <- 1..n, form <- [vm_host, ip] do
      %{
        "_time" => t,
        "service" => service,
        "_msg" => "%Req.TransportError{reason: #{word}} attempt #{i}",
        "host" => form
      }
    end
  end

  defp syslog_lines(hostname, service, class, n) do
    t = DateTime.utc_now() |> DateTime.shift(second: -30) |> DateTime.to_iso8601()
    word = if class == :servfail, do: "SERVFAIL", else: ":nxdomain"

    for i <- 1..n do
      %{
        "_time" => t,
        "service" => service,
        "_msg" => "%Req.TransportError{reason: #{word}} attempt #{i}",
        "hostname" => hostname
      }
    end
  end

  test "below the host threshold: no finding" do
    entries = lines("example_app", "example_app@172.20.1.41", :nxdomain, 20)
    assert NxdomainSpike.detect(entries, server_map: @smap, server_names: []) == []
  end

  test "nxdomain concentrated on one host across services fires once, host-scoped" do
    entries =
      lines("example_app", "example_app@172.20.1.41", :nxdomain, 25) ++
        lines("web_app", "web_app@172.20.1.9", :nxdomain, 20)

    assert [finding] = NxdomainSpike.detect(entries, server_map: @smap, server_names: [])
    assert finding.rule_name == :nxdomain_spike
    assert finding.scope_key == "host-a"
    assert finding.severity == :warning
    assert finding.metadata["count"] == 45
    assert finding.metadata["nxdomain"] == 45
    assert finding.metadata["servfail"] == 0
    assert finding.metadata["services"] == ["example_app", "web_app"]
  end

  test "the same volume spread across two hosts does not fire the host rule" do
    entries =
      lines("example_app", "example_app@172.20.1.41", :nxdomain, 20) ++
        lines("example_app", "example_app@172.20.2.63", :nxdomain, 20)

    assert NxdomainSpike.detect(entries, server_map: @smap, server_names: []) == []
  end

  test "servfail lines count toward the spike, in their own bucket" do
    entries =
      lines("example_app", "example_app@172.20.1.41", :nxdomain, 20) ++
        lines("third_app", "third_app@172.20.1.12", :servfail, 15)

    assert [finding] = NxdomainSpike.detect(entries, server_map: @smap, server_names: [])
    assert finding.metadata["nxdomain"] == 20
    assert finding.metadata["servfail"] == 15
  end

  test "critical at 200 lines on the host" do
    entries = lines("example_app", "example_app@172.20.1.41", :nxdomain, 210)
    assert [finding] = NxdomainSpike.detect(entries, server_map: @smap, server_names: [])
    assert finding.severity == :critical
  end

  test "host-syslog hostname form groups by server without the pool map" do
    entries = syslog_lines("host-c", "example_app", :nxdomain, 35)

    assert [finding] =
             NxdomainSpike.detect(entries, server_map: %{}, server_names: ["host-c"])

    assert finding.scope_key == "host-c"
  end

  test "lines with no resolvable host are skipped, not bucketed as unknown" do
    entries =
      for i <- 1..50 do
        %{"_time" => "t", "service" => "example_app", "_msg" => ":nxdomain #{i}"}
      end

    assert NxdomainSpike.detect(entries, server_map: @smap, server_names: []) == []
  end

  test "scopes enumerates every pooled server even with no entries" do
    assert [] |> NxdomainSpike.scopes(server_map: @smap, server_names: []) |> Enum.sort() == [
             "host-a",
             "host-b"
           ]
  end
end
