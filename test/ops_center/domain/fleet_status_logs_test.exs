defmodule OpsCenter.Domain.FleetStatusLogsTest do
  @moduledoc """
  B-1740: get_logs is the agent surface for every log on the fleet — host
  units (syslog) and VM app logs, all from VictoriaLogs.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Domain.FleetStatus
  alias OpsCenter.VictoriaLogs.Client

  describe "build_logs_query/1" do
    test "project, unit and filter combine; values are quoted" do
      assert {:ok, ~s(service:"coding_agent")} =
               FleetStatus.build_logs_query(project: "coding_agent")

      assert {:ok, ~s(app_name:"patroni")} = FleetStatus.build_logs_query(unit: "patroni")

      assert {:ok, ~s|service:"example_app" AND app_name:"x" AND (level:error)|} =
               FleetStatus.build_logs_query(
                 project: "example_app",
                 unit: "x",
                 filter: " level:error "
               )
    end

    test "a server alone means everything on that host" do
      assert {:ok, "*"} = FleetStatus.build_logs_query(server: "server4")

      assert {:ok, ~s(app_name:"haproxy")} =
               FleetStatus.build_logs_query(server: "server4", unit: "haproxy")
    end

    test "nothing to narrow it is refused, not a fleet-wide dump" do
      assert {:error, msg} = FleetStatus.build_logs_query(project: " ", filter: nil)
      assert msg =~ "at least one of"
    end

    test "a quote in a value cannot break out of the field match" do
      assert {:ok, ~s(service:"a\\"b")} = FleetStatus.build_logs_query(project: ~s(a"b))
    end
  end

  describe "scope_to_host/2" do
    test "keeps this host's syslog and all app logs, drops other hosts' forwarded syslog" do
      assert FleetStatus.scope_to_host(~s(app_name:"patroni"), "server4") ==
               ~s|(app_name:"patroni") AND (hostname:"server4" OR NOT hostname:~"^server[0-9]+$")|

      assert FleetStatus.scope_to_host("*", "server4") ==
               ~s|hostname:"server4" OR NOT hostname:~"^server[0-9]+$"|
    end
  end

  describe "render_log_line/1" do
    test "host syslog shows server and unit" do
      line =
        FleetStatus.render_log_line(%{
          "_time" => "2026-10-04T15:39:15.123Z",
          "hostname" => "server4",
          "app_name" => "patroni",
          "service" => "patroni",
          "level" => "info",
          "_msg" => " INFO: no action. I am (server4), a secondary"
        })

      assert line ==
               "2026-10-04T15:39:15 [server4 patroni] info INFO: no action. I am (server4), a secondary"
    end

    test "an app log shows project and node" do
      line =
        FleetStatus.render_log_line(%{
          "_time" => "2026-10-04T15:39:15Z",
          "service" => "fusebox",
          "host" => "fusebox@10.80.4.1",
          "level" => "warning",
          "_msg" => "HostReboot: quiesced 6/6 guest(s) before the reboot []"
        })

      assert line =~ "[fusebox fusebox@10.80.4.1] warning HostReboot: quiesced 6/6"
    end
  end

  test "summarize_sources/1 splits apps from host units, summed and sorted" do
    rows = [
      %{"service" => "", "app_name" => "haproxy", "lines" => "140000"},
      %{"service" => "", "app_name" => "patroni", "lines" => "524"},
      %{"service" => "coding_agent", "app_name" => "", "lines" => "3475"},
      %{"service" => "ops_center", "app_name" => "", "lines" => "47046"},
      %{"service" => "", "app_name" => "", "lines" => "9"}
    ]

    assert %{
             "apps" => [%{"name" => "ops_center", "lines" => 47_046}, %{"name" => "coding_agent"}],
             "host_units" => [%{"name" => "haproxy", "lines" => 140_000}, %{"name" => "patroni"}]
           } = FleetStatus.summarize_sources(rows)
  end

  test "server_url/1 points at the host's fc-bridge VictoriaLogs" do
    assert Client.server_url("server5") == "http://172.20.5.1:9428"
    assert Client.server_url("not-a-server") == nil
    assert {:error, :unknown_server} = Client.query_server("nope", "*")
  end
end
