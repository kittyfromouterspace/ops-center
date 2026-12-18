defmodule OpsCenter.Insight.DbSharedTest do
  @moduledoc """
  B-2494: rule db_shared. Replay of 2026-11-01: pg_bouncer_pool_wedged on
  server6 (databases example_app) at 05:24, and a example_app connection_failure
  log finding at 06:20, group into one situation rooted at database:example_app.
  Same-hour controls on other databases stay out.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.Correlator.Rules.DbShared
  alias OpsCenter.Insight.EntityGraph

  @graph EntityGraph.build(%{
           replicas: [
             {"example_app", "server4"},
             {"example_app", "server5"},
             {"example_app", "server6"},
             {"ops_center", "server4"},
             {"ops_center", "server5"},
             {"other_app", "server4"}
           ],
           projects: [
             %{
               slug: "example_app",
               database_name: "example_app",
               domain: "app.example.com",
               domains: []
             },
             %{slug: "ops_center", database_name: "ops_center", domain: nil, domains: []},
             %{
               slug: "other_app",
               database_name: "other_app",
               domain: nil,
               domains: []
             }
           ]
         })

  defp wedge do
    Correlator.observation(%{
      id: "a-wedge",
      alert_type: :pg_bouncer_pool_wedged,
      service_name: "pgbouncer_pool:server6",
      category: :database,
      severity: :critical,
      message: "server6: PgBouncer holds 0 leader connections for example_app while other hosts hold 160.",
      metadata: %{"databases" => ["example_app"], "server" => "server6"},
      first_failed_at: ~U[2026-11-01 05:24:13Z],
      status: :active
    })
  end

  defp finding(id, slug, rule, at) do
    Correlator.log_finding_observation(%{
      id: id,
      project_slug: slug,
      rule_name: rule,
      scope_key: slug,
      severity: :warning,
      message: "#{rule} on #{slug}",
      metadata: %{},
      detected_at: at,
      updated_at: at
    })
  end

  test "the 2026-11-01 replay groups the wedge with example_app's connection failures only" do
    obs = [
      wedge(),
      finding("mm", "example_app", "connection_failure", ~U[2026-11-01 06:20:02Z]),
      finding("oc", "ops_center", "connection_failure", ~U[2026-11-01 05:50:14Z]),
      finding("lf", "other_app", "error_rate_spike", ~U[2026-11-01 05:30:00Z])
    ]

    assert [edge] = DbShared.edges(obs, @graph)
    assert %{rule: "db_shared", from: "a-wedge", to: "lf-mm"} = edge
    assert edge.numbers["database"] == "example_app"
    assert edge.numbers["server"] == "server6"
    assert edge.numbers["lag_s"] == 3349

    [situation] = Correlator.correlate(obs, @graph)
    assert situation.rule == "db_shared"
    assert situation.root_entities == ["database:example_app"]
    assert situation.members == ["alerts:a-wedge", "log_findings:mm"]
    assert "database:example_app" in situation.entities
    assert situation.title =~ "database example_app"
    # host_fanout also links them (the wedge names server6, which hosts
    # example_app); the database root is the more specific one and wins.
    why = Correlator.why(situation)

    assert Enum.any?(
             why,
             &(&1 =~ "database example_app problem on server6 precedes a symptom on example_app")
           )

    assert Enum.any?(why, &(&1 =~ "host server6 problem"))
  end

  test "a pooler-on-a-host root does not claim the project's replicas on other hosts" do
    graph =
      EntityGraph.build(%{
        replicas: [{"example_app", "server4"}],
        projects: [%{slug: "example_app", database_name: "example_app"}]
      })

    obs = [wedge(), finding("mm", "example_app", "connection_failure", ~U[2026-11-01 05:30:00Z])]
    assert DbShared.edges(obs, graph) == []
  end

  test "outside the window, or a non-database root, links nothing" do
    late = finding("mm", "example_app", "connection_failure", ~U[2026-11-01 06:30:00Z])
    assert DbShared.edges([wedge(), late], @graph) == []

    not_db = %{wedge() | category: "platform"}
    soon = finding("mm", "example_app", "connection_failure", ~U[2026-11-01 05:30:00Z])
    assert DbShared.edges([not_db, soon], @graph) == []
  end

  test "databases/1 reads every metadata shape and ignores 'unknown'" do
    assert DbShared.databases(%{metadata: %{"databases" => ["a", "b"]}}) == ["a", "b"]
    assert DbShared.databases(%{metadata: %{"database" => "c"}}) == ["c"]
    assert DbShared.databases(%{metadata: %{"database_name" => "unknown"}}) == []
    assert DbShared.databases(%{metadata: nil}) == []
  end
end
