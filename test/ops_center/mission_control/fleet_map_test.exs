defmodule OpsCenter.MissionControl.FleetMapTest do
  @moduledoc "B-2495 (c): the fleet map — what runs where, coloured by the worst situation touching each host."
  use ExUnit.Case, async: true

  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.MissionControl.FleetMap

  @now ~U[2026-11-07 12:00:00Z]

  @graph EntityGraph.build(%{
           replicas: [{"example_app", "server6"}, {"example_app", "server4"}, {"blog", "server4"}],
           projects: [
             %{
               slug: "example_app",
               database_name: "example_app",
               domain: "app.example.com",
               domains: []
             },
             %{slug: "blog", database_name: "blog", domain: nil, domains: []}
           ],
           databases: [%{name: "example_app", primary_server: "server5"}],
           services: [%{name: "pgbouncer.service", hosts: ["server4"], criticality: :high}]
         })

  defp metric(server, type, value, ago_s, labels \\ %{}) do
    %{
      server: server,
      metric_type: type,
      value: value,
      recorded_at: DateTime.shift(@now, second: -ago_s),
      labels: labels
    }
  end

  defp situation(band, attrs), do: Map.merge(%{band: band, projects: [], entities: [], root_entities: []}, attrs)

  defp map(situations, extra \\ %{}) do
    FleetMap.assemble(
      Map.merge(
        %{
          graph: @graph,
          servers: [
            %{name: "server4"},
            %{name: "server5"},
            %{name: "server6"},
            %{name: "server7"}
          ],
          situations: situations
        },
        extra
      )
    )
  end

  defp host(fleet, name), do: Enum.find(fleet, &(&1.name == name))

  test "what runs where: projects, database primaries, services with criticality" do
    fleet = map([])

    assert %{
             projects: [%{slug: "blog"}, %{slug: "example_app", user_facing: true}],
             services: [s]
           } =
             host(fleet, "server4")

    assert s == %{name: "pgbouncer.service", criticality: "high"}
    assert host(fleet, "server5").databases == ["example_app"]

    assert host(fleet, "server7") == %{
             name: "server7",
             band: nil,
             situation_count: 0,
             projects: [],
             databases: [],
             services: [],
             metrics: %{},
             psi: nil
           }
  end

  test "a host takes the worst band of situations touching it, by server, project or database primary" do
    fleet =
      map([
        situation("P3", %{entities: ["server:server7"]}),
        situation("P2", %{
          projects: ["blog"],
          entities: ["alert_type:all_replicas_down", "project:blog"]
        }),
        situation("P1", %{
          root_entities: ["database:example_app"],
          entities: ["database:example_app"]
        })
      ])

    # server5: only the example_app database primary → the P1
    assert %{band: "P1", situation_count: 1} = host(fleet, "server5")

    # server4: blog (P2) runs there; example_app's situation is about its DATABASE (not the project)
    assert %{band: "P2", situation_count: 1} = host(fleet, "server4")
    assert %{band: "P3"} = host(fleet, "server7")
    assert host(fleet, "server6").band == nil

    # worst first
    assert Enum.map(fleet, & &1.name) == ["server5", "server4", "server7", "server6"]

    # each project on a card carries its own worst band
    assert [%{slug: "blog", band: "P2"}, %{slug: "example_app", band: nil}] =
             host(fleet, "server4").projects
  end

  test "coding-agent #322: CVE situations colour the project CHIP, never the host" do
    advisory =
      situation("P2", %{
        rule: "same_advisory",
        rules: ["same_advisory"],
        projects: ["example_app"],
        entities: ["advisory:EEF-1", "alert_type:dep_vulnerable", "project:example_app"]
      })

    deps_only =
      situation("P3", %{
        rule: "single",
        projects: ["blog"],
        entities: ["alert_type:dep_vulnerable", "project:blog"]
      })

    fleet = map([advisory, deps_only])

    assert %{band: nil, situation_count: 0} = host(fleet, "server4")
    assert host(fleet, "server6").band == nil

    # chips keep the full band (worst first)
    assert [%{slug: "example_app", band: "P2"}, %{slug: "blog", band: "P3"}] =
             host(fleet, "server4").projects
  end

  test "a same_advisory naming the host directly (a host package CVE) still does not colour it" do
    host_cve =
      situation("P2", %{
        rule: "same_advisory",
        rules: ["same_advisory"],
        entities: ["advisory:USN-1", "alert_type:host_vulnerable", "server:server4"]
      })

    assert %{band: nil, situation_count: 0} = host(map([host_cve]), "server4")
  end

  test "a project situation in a non-host category (not excluded) colours only the chip" do
    sec =
      situation("P3", %{
        rule: "single",
        projects: ["blog"],
        entities: ["alert_type:host_new_listener", "project:blog"]
      })

    fleet = map([sec])
    assert host(fleet, "server4").band == nil
    assert [%{slug: "blog", band: "P3"} | _] = host(fleet, "server4").projects
  end

  test "shared_symptom (a log finding on the project) and db_shared DO colour the host" do
    symptom =
      situation("P2", %{
        rule: "shared_symptom",
        rules: ["shared_symptom"],
        projects: ["example_app"],
        members: ["log_findings:1", "log_findings:2"],
        entities: ["error:nxdomain", "project:example_app"]
      })

    db =
      situation("P1", %{
        rule: "db_shared",
        rules: ["db_shared", "host_fanout"],
        projects: ["example_app"],
        root_entities: ["database:example_app"],
        entities: ["alert_type:pg_bouncer_pool_wedged", "database:example_app", "server:server6"]
      })

    assert %{band: "P2"} = host(map([symptom]), "server4")
    fleet = map([symptom, db])
    # server6 is named by the db_shared situation; server5 holds the primary
    assert %{band: "P1", situation_count: 2} = host(fleet, "server6")
    assert %{band: "P1"} = host(fleet, "server5")
  end

  test "a host alert colours its own host only, not every host its projects run on (prod 2026-11-07)" do
    storage =
      situation("P3", %{
        rule: "single",
        projects: ["blog", "example_app"],
        entities: [
          "alert_type:host_storage_pressure",
          "project:blog",
          "project:example_app",
          "server:server5"
        ]
      })

    fleet = map([storage])
    assert %{band: "P3", situation_count: 1} = host(fleet, "server5")
    assert host(fleet, "server4").band == nil
    assert host(fleet, "server6").band == nil
    # the chips still carry it
    assert Enum.all?(host(fleet, "server4").projects, &(&1.band == "P3"))
  end

  test "metrics: newest of each type, load's 1-minute window; worst replica PSI with its project" do
    fleet =
      map([], %{
        metrics: [
          metric("server4", :disk, 61.0, 300),
          metric("server4", :disk, 64.0, 60),
          metric("server4", :memory, 70.0, 60),
          metric("server4", :load, 3.5, 60, %{"window" => "1"}),
          # newer than the 1-minute row: only the window keeps it out
          metric("server4", :load, 9.9, 30, %{"window" => "15"})
        ],
        replicas: [
          %{project: "blog", server: "server4", psi: 0.4},
          %{project: "example_app", server: "server4", psi: 12.5},
          %{project: "example_app", server: "server6", psi: nil}
        ]
      })

    s4 = host(fleet, "server4")
    assert %{disk: 64.0, memory: 70.0, load1: 3.5} = s4.metrics
    refute Map.has_key?(s4.metrics, :load)
    assert s4.psi == %{value: 12.5, project: "example_app"}
    assert host(fleet, "server6").psi == nil
  end
end
