defmodule OpsCenter.Insight.EntityGraphLoadTest do
  @moduledoc """
  B-2494: EntityGraph.load/0 against real rows. Every load failure degrades to
  an empty graph, so a broken read would be silent: this proves each new edge
  actually arrives from the database.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Database
  alias OpsCenter.Domain.DependencySnapshot
  alias OpsCenter.Domain.DepPackageAdvisory
  alias OpsCenter.Domain.ManagedService
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory
  alias OpsCenter.Insight.EntityGraph

  test "load/0 reads replicas, databases, managed services, domains and advised locks" do
    n = System.unique_integer([:positive])
    s_app = Factory.create!(:server, %{name: "eg-app-#{n}"})
    s_db = Factory.create!(:server, %{name: "eg-db-#{n}"})

    p =
      Factory.create!(:project, %{
        slug: "eg-#{n}",
        database_name: "egdb#{n}",
        domain: "eg#{n}.example",
        domains: ["api.eg#{n}.example"]
      })

    ReplicaState
    |> Ash.Changeset.for_create(:create, %{project_id: p.id, server_id: s_app.id, health: :ok}, authorize?: false)
    |> Ash.create!()

    Database.create!(%{name: "egdb#{n}", primary_server_id: s_db.id}, authorize?: false)

    ManagedService.create!(
      %{
        name: "egsvc#{n}",
        kind: :host_unit,
        hosts: [s_app.name],
        criticality: :high,
        enabled: true
      },
      authorize?: false
    )

    DepPackageAdvisory
    |> Ash.Changeset.for_create(
      :upsert,
      %{
        package_name: "egpkg#{n}",
        ecosystem: :elixir,
        version: "1.0.0",
        ghsa_id: "EG-#{n}",
        last_seen_at: DateTime.utc_now()
      },
      authorize?: false
    )
    |> Ash.create!()

    # an older snapshot without the package, then the latest one with it
    for {lock, at} <- [
          {%{}, ~U[2026-10-01 00:00:00Z]},
          {%{"egpkg#{n}" => "1.0.0"}, ~U[2026-11-01 00:00:00Z]}
        ] do
      %{
        build_queue_id: Ecto.UUID.generate(),
        project_id: p.id,
        elixir_lock: lock,
        captured_at: at
      }
      |> DependencySnapshot.create!(authorize?: false)
      |> then(fn snap ->
        OpsCenter.Repo.query!("UPDATE dependency_snapshots SET inserted_at = $1 WHERE id = $2", [
          at,
          Ecto.UUID.dump!(snap.id)
        ])
      end)
    end

    g = EntityGraph.load()

    assert EntityGraph.neighbours(g, "project:#{p.slug}") == [
             {"depends_on", "package:egpkg#{n}@1.0.0"},
             {"runs_on", "server:#{s_app.name}"},
             {"serves", "domain:api.eg#{n}.example"},
             {"serves", "domain:eg#{n}.example"},
             {"uses", "database:egdb#{n}"}
           ]

    assert {"primary_on", "server:#{s_db.name}"} in EntityGraph.neighbours(g, "database:egdb#{n}")

    assert {"runs_service", "managed_service:egsvc#{n}"} in EntityGraph.neighbours(
             g,
             "server:#{s_app.name}"
           )

    assert g.criticality["egsvc#{n}"] == "high"
  end

  test "B-2500: load/0 builds server_of_ip from observed_ip and the project cluster IP" do
    n = System.unique_integer([:positive])

    # A `serverN` name with a cluster-octet block (server1/2/4/5), so the
    # overlay address is derivable.
    s = Factory.create!(:server, %{name: "server4"})

    p =
      Factory.create!(:project, %{slug: "eg-net-#{n}", network_id: 7})

    version = String.duplicate("ab", 32)

    # observed_ip is only accepted by `record_heartbeat` (the Fusebox pump's
    # action), not by `create` — the single-writer rule.
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: p.id,
        server_id: s.id,
        placement_name: "default",
        health: :ok,
        observed_ip: "172.20.4.177",
        observed_version: version,
        last_heartbeat_at: DateTime.utc_now()
      },
      authorize?: false
    )
    |> Ash.create!()

    g = EntityGraph.load()

    assert g.server_of_ip["172.20.4.177"] == "server4"

    # The overlay/cluster address the replica's BEAM name and log lines carry.
    cluster_ip = OpsCenter.Topology.project_cluster_ip(7, "server4", version, "default")
    assert cluster_ip =~ ~r|^10\.10\.7\.|
    assert g.server_of_ip[cluster_ip] == "server4"
  end
end
