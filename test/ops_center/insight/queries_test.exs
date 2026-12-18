defmodule OpsCenter.Insight.QueriesTest do
  @moduledoc """
  B-2481: the agent's read side — the ranked queue, one situation's evidence
  bundle with members as citable SIGNAL rows, and entity timelines.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Insight.CorrelateJob
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Queries
  alias OpsCenter.Insight.Signals
  alias OpsCenter.Insight.Situation

  defp alert(scope, attrs) do
    Alert.upsert_for_service!(
      Map.merge(
        %{
          service_name: scope,
          alert_type: :dep_vulnerable,
          severity: :warning,
          status: :active,
          metadata: %{}
        },
        attrs
      ),
      authorize?: false
    )
  end

  setup do
    graph = EntityGraph.build([{"blog", "server4"}, {"ops_center", "server5"}])

    alert("blog/ash@3.37.1", %{
      message: "blog: ash 3.37.1 has active advisory GHSA-T: one tenant can take over another tenant's records",
      metadata: %{"ghsa_id" => "GHSA-T", "project_slug" => "blog"}
    })

    alert("blog/bandit@1.13.1", %{
      message: "blog: bandit amplifies memory use",
      metadata: %{"ghsa_id" => "GHSA-M", "project_slug" => "blog"}
    })

    alert("ops_center/bandit@1.13.1", %{
      message: "ops_center: bandit amplifies memory use",
      metadata: %{"ghsa_id" => "GHSA-M", "project_slug" => "ops_center"}
    })

    {:ok, _} = CorrelateJob.run(graph: graph)
    %{graph: graph}
  end

  test "the ranked queue is scored, most important first" do
    {:ok, ranked} = Situation.ranked(authorize?: false)

    assert Enum.all?(
             ranked,
             &(is_integer(&1.score) and &1.band in ~w(P1 P2 P3 P4) and
                 &1.scorer_version == OpsCenter.Insight.Scorer.version())
           )

    assert Enum.map(ranked, & &1.score) == Enum.sort(Enum.map(ranked, & &1.score), :desc)
    # The one-project tenancy break outranks the two-project memory advisory.
    assert "advisory:GHSA-T" in hd(ranked).entities
  end

  test "get_situation returns members as signal rows, the evidence, the factors and the neighbourhood",
       %{graph: graph} do
    s = Situation.by_key!("same_advisory:advisory:GHSA-M", authorize?: false)

    Signals.emit(%{
      kind: :change,
      source_ref: "test:deploy",
      entities: ["project:ops_center"],
      facts: %{"what" => "deploy"}
    })

    Signals.emit(%{kind: :change, source_ref: "test:elsewhere", entities: ["project:unrelated"]})

    {:ok, bundle} = Queries.get_situation(s.id, graph: graph)

    assert bundle.member_count == 2
    assert length(bundle.members) == 2
    assert Enum.all?(bundle.members, &(&1.kind == :alert_fired and is_binary(&1.id)))
    assert Enum.sort(Enum.map(bundle.members, & &1.source_ref)) == Enum.sort(s.members)

    assert [%{"rule" => "same_advisory", "from" => "alerts:" <> _, "to" => "alerts:" <> _}] =
             bundle.evidence_edges

    assert Enum.any?(bundle.factors, &(&1["name"] == "security_class"))
    assert "project:ops_center" in bundle.neighbourhood
    assert [%{source_ref: "test:deploy"}] = bundle.recent_changes
  end

  test "B-2494: a project situation's neighbourhood lists its hosts, database, domains, packages and services" do
    graph =
      EntityGraph.build(%{
        replicas: [{"example_app", "server6"}],
        projects: [
          %{
            slug: "example_app",
            database_name: "example_app",
            domain: "app.example.com",
            domains: []
          }
        ],
        services: [%{name: "pgbouncer.service", hosts: ["server6"], criticality: :high}],
        advisories: [%{package: "ash", version: "3.37.1", ghsa_id: "EEF-1"}],
        locks: [{"example_app", %{"ash" => "3.37.1"}}]
      })

    s = %{root_entities: ["project:example_app"], entities: ["project:example_app"]}

    assert Queries.neighbourhood(s, graph) == [
             "database:example_app",
             "domain:app.example.com",
             "managed_service:pgbouncer.service",
             "package:ash@3.37.1",
             "server:server6"
           ]

    # a database root: its projects and primary
    db = %{root_entities: ["database:example_app"], entities: []}
    assert Queries.neighbourhood(db, graph) == ["project:example_app"]
  end

  test "get_situation on an unknown id is not_found" do
    assert {:error, :not_found} = Queries.get_situation(Ecto.UUID.generate())
  end

  test "entity_timeline returns every signal naming the entity, newest first" do
    Signals.emit(%{
      kind: :change,
      source_ref: "test:later",
      entities: ["project:blog"],
      observed_at: DateTime.shift(DateTime.utc_now(), minute: 1)
    })

    {:ok, rows} = Queries.entity_timeline("project:blog")

    assert hd(rows).source_ref == "test:later"
    assert Enum.count(rows, &(&1.kind == :alert_fired)) == 2

    assert Enum.map(rows, & &1.observed_at) ==
             Enum.sort(Enum.map(rows, & &1.observed_at), {:desc, DateTime})
  end

  test "the MCP actions run through Ash with an actor" do
    admin = %{platform_role: :admin, id: Ecto.UUID.generate()}
    s = Situation.by_key!("same_advisory:advisory:GHSA-M", authorize?: false)

    assert {:ok, %{id: id}} = Situation.get_situation(s.id, actor: admin)
    assert id == s.id

    assert {:ok, [_ | _]} =
             OpsCenter.Insight.Signal.entity_timeline("project:blog", nil, actor: admin)
  end
end
