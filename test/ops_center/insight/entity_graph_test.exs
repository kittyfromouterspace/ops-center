defmodule OpsCenter.Insight.EntityGraphTest do
  @moduledoc "B-2494: EntityGraph v2 — a golden graph covering every edge type, and neighbours/2."
  use ExUnit.Case, async: true

  alias OpsCenter.Insight.EntityGraph

  @inputs %{
    replicas: [
      {"example_app", "server4"},
      {"example_app", "server6"},
      {"blog", "server4"},
      {nil, "server9"}
    ],
    projects: [
      %{
        slug: "example_app",
        database_name: "example_app",
        domain: "app.example.com",
        domains: ["api.app.example.com"]
      },
      %{slug: "blog", database_name: "blog", domain: nil, domains: []},
      %{slug: "build_agent", database_name: nil, domain: "", domains: nil}
    ],
    databases: [
      %{name: "example_app", primary_server: "server5"},
      %{name: "blog", primary_server: nil}
    ],
    services: [
      %{
        name: "pgbouncer.service",
        hosts: ["server4", "server6"],
        criticality: :high,
        enabled: true
      },
      %{name: "chat-vm", hosts: ["server5"], criticality: :normal, enabled: false}
    ],
    advisories: [%{package: "ash", version: "3.37.1", ghsa_id: "EEF-CVE-2026-1"}],
    locks: [
      {"example_app", %{"ash" => "3.37.1", "jason" => "1.4.4"}},
      {"blog", %{"ash" => "3.38.0"}}
    ]
  }

  setup do
    %{g: EntityGraph.build(@inputs)}
  end

  test "golden: every edge type, both directions", %{g: g} do
    assert EntityGraph.neighbours(g, "project:example_app") == [
             {"depends_on", "package:ash@3.37.1"},
             {"runs_on", "server:server4"},
             {"runs_on", "server:server6"},
             {"serves", "domain:api.app.example.com"},
             {"serves", "domain:app.example.com"},
             {"uses", "database:example_app"}
           ]

    assert EntityGraph.neighbours(g, "server:server4") == [
             {"hosts", "project:blog"},
             {"hosts", "project:example_app"},
             {"runs_service", "managed_service:pgbouncer.service"}
           ]

    assert EntityGraph.neighbours(g, "server:server5") == [{"primary_of", "database:example_app"}]

    assert EntityGraph.neighbours(g, "database:example_app") == [
             {"primary_on", "server:server5"},
             {"used_by", "project:example_app"}
           ]

    assert EntityGraph.neighbours(g, "managed_service:pgbouncer.service") == [
             {"runs_on", "server:server4"},
             {"runs_on", "server:server6"}
           ]

    assert EntityGraph.neighbours(g, "domain:app.example.com") == [
             {"served_by", "project:example_app"}
           ]

    assert EntityGraph.neighbours(g, "package:ash@3.37.1") == [
             {"affected_by", "advisory:EEF-CVE-2026-1"},
             {"depended_on_by", "project:example_app"}
           ]

    assert EntityGraph.neighbours(g, "advisory:EEF-CVE-2026-1") == [
             {"affects", "package:ash@3.37.1"}
           ]
  end

  test "what is left out", %{g: g} do
    # a disabled service, an unadvised package, a version the advisory does not name
    assert EntityGraph.neighbours(g, "managed_service:chat-vm") == []
    assert EntityGraph.neighbours(g, "package:jason@1.4.4") == []
    refute {"depends_on", "package:ash@3.38.0"} in EntityGraph.neighbours(g, "project:blog")
    # a blank database primary, a nil replica project, blank domains
    assert EntityGraph.neighbours(g, "database:blog") == [{"used_by", "project:blog"}]
    assert EntityGraph.neighbours(g, "server:server9") == []
    assert EntityGraph.neighbours(g, "project:build_agent") == []
    assert EntityGraph.neighbours(g, "nonsense") == []
  end

  test "attributes: user_facing and criticality", %{g: g} do
    assert EntityGraph.user_facing?(g, "example_app")
    refute EntityGraph.user_facing?(g, "blog")
    assert g.criticality["pgbouncer.service"] == "high"
  end

  test "the v1 pair form still builds, and the helpers read through neighbours" do
    g = EntityGraph.build([{"blog", "server4"}])
    assert EntityGraph.projects_on(g, "server4") == MapSet.new(["blog"])
    assert EntityGraph.projects_using(g, "blog") == MapSet.new()
    assert EntityGraph.neighbours(EntityGraph.empty(), "project:blog") == []
  end

  test "B-2500: server_of_ip rides on the graph (build), defaults to empty" do
    g =
      EntityGraph.build(%{
        replicas: [{"p", "server1"}],
        server_of_ip: %{"10.10.1.168" => "server1"}
      })

    assert g.server_of_ip == %{"10.10.1.168" => "server1"}

    assert EntityGraph.build([{"p", "server1"}]).server_of_ip == %{}
    assert EntityGraph.empty().server_of_ip == %{}
  end
end
