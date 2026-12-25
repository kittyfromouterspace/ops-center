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
      assert {:ok, ~s|(service:"coding_agent" OR (app_name:"coding_agent" AND hostname:~"^coding-agent-[0-9a-f]{12}$"))|} =
               FleetStatus.build_logs_query(project: "coding_agent")

      assert {:ok, ~s(app_name:"patroni")} = FleetStatus.build_logs_query(unit: "patroni")

      assert {:ok,
              ~s|(service:"example_app" OR (app_name:"example_app" AND hostname:~"^example-app-[0-9a-f]{12}$")) AND app_name:"x" AND (level:error)|} =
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
      assert {:ok, query} = FleetStatus.build_logs_query(project: ~s(a"b))
      assert query =~ ~s(service:"a\\"b")
      assert query =~ ~s(app_name:"a\\"b")
      refute query =~ ~s(a"b)
    end
  end

  # B-64: an `environment` filter without a project becomes the OR of the
  # environment's projects (resolved from the database by the caller).
  describe "build_logs_query/1 with projects" do
    test "ORs each project's match, parenthesised, ANDed with the rest" do
      assert {:ok, query} =
               FleetStatus.build_logs_query(
                 projects: ["example_app", "example_app_test"],
                 filter: "level:error"
               )

      assert query ==
               ~s|((service:"example_app" OR (app_name:"example_app" AND hostname:~"^example-app-[0-9a-f]{12}$")) OR | <>
                 ~s|(service:"example_app_test" OR (app_name:"example_app_test" AND hostname:~"^example-app-test-[0-9a-f]{12}$"))) AND (level:error)|
    end

    test "project_logs_match/1 is the per-project match get_vm_logs uses" do
      assert FleetStatus.project_logs_match("example_app") ==
               FleetStatus.vm_logs_query("example_app", nil)
    end
  end

  # Non-BEAM guests (runtime PHP/Node) log over UDP syslog: VictoriaLogs files
  # those lines under `app_name` (the tag) + `hostname` (the VM name), with no
  # `service`. They are the project's app logs all the same.
  describe "vm_logs_query/2" do
    test "matches the project's service lines and its guest syslog lines" do
      assert FleetStatus.vm_logs_query("example_app", nil) ==
               ~s|service:"example_app" OR (app_name:"example_app" AND hostname:~"^example-app-[0-9a-f]{12}$")|
    end

    test "ANDs in a filter, parenthesised" do
      assert FleetStatus.vm_logs_query("example_app", " level:error ") ==
               ~s|(service:"example_app" OR (app_name:"example_app" AND hostname:~"^example-app-[0-9a-f]{12}$")) AND (level:error)|
    end

    test "regex metacharacters in a slug are escaped in the hostname match" do
      assert FleetStatus.vm_logs_query("a.b", nil) =~ ~s|hostname:~"^a\\\\.b-[0-9a-f]{12}$"|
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

  test "summarize_sources/1 lists a guest's syslog lines as its project's app" do
    rows = [
      %{"service" => "example_app", "app_name" => "", "hostname" => "", "lines" => "20"},
      %{
        "service" => "",
        "app_name" => "example_app",
        "hostname" => "example-app-0123456789ab",
        "lines" => "23"
      },
      %{"service" => "", "app_name" => "fusebox", "hostname" => "server1", "lines" => "1282"},
      %{"service" => "fusebox", "app_name" => "", "hostname" => "", "lines" => "1439"},
      %{"service" => "", "app_name" => "haproxy", "hostname" => "", "lines" => "500"}
    ]

    assert %{"apps" => apps, "host_units" => units} = FleetStatus.summarize_sources(rows)

    assert apps == [
             %{"name" => "fusebox", "lines" => 1439},
             %{"name" => "example_app", "lines" => 43}
           ]

    assert units == [
             %{"name" => "fusebox", "lines" => 1282},
             %{"name" => "haproxy", "lines" => 500}
           ]
  end

  test "server_url/1 points at the host's fc-bridge VictoriaLogs" do
    assert Client.server_url("server5") == "http://172.20.5.1:9428"
    assert Client.server_url("not-a-server") == nil
    assert {:error, :unknown_server} = Client.query_server("nope", "*")
  end
end
