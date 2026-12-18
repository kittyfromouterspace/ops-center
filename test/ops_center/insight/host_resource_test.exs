defmodule OpsCenter.Insight.HostResourceTest do
  @moduledoc """
  B-2624: host storage + Patroni + host-syslog ENOSPC on one host are one
  situation. The server5 raft wedges (11-06/07/08) replayed at P4 because the
  Patroni alert named no server and rsyslogd's lines (from the host's
  `hostname` / 10.80.5.1) mapped to no server either.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.Correlator.Rules.HostResource
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Signals
  alias OpsCenter.LogAnalysis.Rules.TransportErrorClass

  @t ~U[2026-11-08 05:00:00Z]

  describe "where a line or alert is" do
    test "server_of_host: VM bridge, WireGuard mgmt, and host syslog's bare hostname" do
      assert Correlator.server_of_host("example_app@172.20.7.41") == "server7"
      assert Correlator.server_of_host("10.80.5.1") == "server5"
      assert Correlator.server_of_host("server5") == "server5"
      assert Correlator.server_of_host("ops-laptop") == nil
      assert Correlator.server_of_host(nil) == nil
    end

    test "distinct_hosts reads host syslog's hostname" do
      assert TransportErrorClass.distinct_hosts([
               %{"hostname" => "server5", "app_name" => "rsyslogd"}
             ]) == ["server5"]
    end

    test "a Patroni alert names its server: member name, member map, absent: scope, divergent views" do
      base = %{alert_type: :patroni_member_unhealthy, severity: :warning}
      ents = fn alert, meta -> Signals.alert_entities(Map.put(alert, :metadata, meta), []) end

      assert "server:server5" in ents.(Map.put(base, :service_name, "member:server5"), %{
               "member" => "server5"
             })

      assert "server:server5" in ents.(Map.put(base, :service_name, "member:x"), %{
               "member" => %{"member" => "server5"}
             })

      assert "server:server5" in ents.(Map.put(base, :service_name, "absent:server5"), %{})

      views = %{
        "10.80.3.1" => "server3=replica/streaming, server4=leader/running",
        "10.80.5.1" => "server3=replica/streaming, server4=leader/running, server5=replica/streaming"
      }

      e = ents.(Map.put(base, :service_name, "divergent-views"), %{"views" => views})
      assert "server:server5" in e
      refute "server:server4" in e
    end

    test "a log finding with no recorded hosts falls back to its evidence lines" do
      obs =
        Correlator.log_finding_observation(%{
          id: "f",
          rule_name: :transport_error_class,
          scope_key: "rsyslogd/enospc",
          severity: :critical,
          metadata: %{"hosts" => [], "error_class" => "enospc"},
          evidence: %{"entries" => [%{"hostname" => "server5", "app_name" => "rsyslogd"}]},
          detected_at: @t
        })

      assert "server:server5" in obs.entities
      assert "error:enospc" in obs.entities
    end
  end

  describe "rule host_resource" do
    defp patroni(at, server \\ "server5") do
      Correlator.observation(%{
        id: "p-#{server}",
        alert_type: :patroni_member_unhealthy,
        service_name: "member:#{server}",
        severity: :warning,
        category: :database,
        message: "#{server} absent from the majority",
        metadata: %{"member" => server},
        first_failed_at: at,
        status: :active
      })
    end

    defp enospc(at, host \\ "server5", class \\ "enospc") do
      Correlator.log_finding_observation(%{
        id: "e-#{host}-#{class}",
        rule_name: :transport_error_class,
        scope_key: "rsyslogd/#{class}",
        severity: :critical,
        message: "rsyslogd: No space left on device",
        metadata: %{"hosts" => [host], "error_class" => class},
        detected_at: at
      })
    end

    test "a data-path alert and a resource error on the same host link, rooted at the host" do
      obs = [patroni(@t), enospc(DateTime.shift(@t, minute: 3))]

      assert [
               %{
                 rule: "host_resource",
                 numbers: %{"server" => "server5", "error_class" => "enospc"}
               }
             ] = HostResource.edges(obs, EntityGraph.empty())

      [s] = Correlator.correlate(obs, EntityGraph.empty())
      assert s.rule == "host_resource"
      assert s.root_entities == ["server:server5"]
      assert s.title =~ "server5: enospc"
      assert Enum.any?(Correlator.why(s), &(&1 =~ "enospc on server5"))
    end

    test "a long-open root still links a fresh resource error; one from well before it does not" do
      assert [_] =
               HostResource.edges(
                 [patroni(DateTime.shift(@t, day: -3)), enospc(@t)],
                 EntityGraph.empty()
               )

      assert [] =
               HostResource.edges(
                 [patroni(@t), enospc(DateTime.shift(@t, minute: -61))],
                 EntityGraph.empty()
               )
    end

    test "another host, or a non-resource class, does not link" do
      assert [] = HostResource.edges([patroni(@t), enospc(@t, "server4")], EntityGraph.empty())

      assert [] =
               HostResource.edges(
                 [patroni(@t), enospc(@t, "server5", "nxdomain")],
                 EntityGraph.empty()
               )
    end
  end
end
