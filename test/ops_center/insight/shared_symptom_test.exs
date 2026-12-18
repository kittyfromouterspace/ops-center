defmodule OpsCenter.Insight.SharedSymptomTest do
  @moduledoc """
  B-2491 golden: the 2026-11-04 third_app DNS outage. One
  project, two replicas on two hosts, one error class (nxdomain), logged only as
  warnings, continuous for ~3 days 19 hours. It must become ONE situation,
  rooted at the project, scored at least P2. example_app's unrelated failures
  that afternoon (HTTP 404s, ENOSPC on one ingest VM) must stay out of it.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Scorer

  @now ~U[2026-11-04 18:45:00Z]
  @graph EntityGraph.build([
           {"third_app", "server4"},
           {"third_app", "server5"},
           {"example_app", "server4"},
           {"example_app", "server5"},
           {"example_app", "server6"},
           {"example_app", "server7"}
         ])

  defp finding(id, slug, attrs) do
    Correlator.log_finding_observation(
      Map.merge(
        %{
          id: id,
          rule_name: :transport_error_class,
          project_slug: slug,
          severity: :warning,
          message: id,
          detected_at: DateTime.shift(@now, minute: -10),
          updated_at: @now,
          metadata: %{}
        },
        attrs
      )
    )
  end

  # The real third_app finding shape (TransportErrorClass): both replicas, nxdomain,
  # first detected at the 10-31 boot and re-detected ever since.
  defp sce_nxdomain do
    finding("third-nx", "third_app", %{
      scope_key: "third_app/nxdomain",
      detected_at: ~U[2026-10-31 23:45:00Z],
      metadata: %{
        "error_class" => "nxdomain",
        "hosts" => [
          "third_app_ad8dc0cc1df2@172.20.4.113",
          "third_app_ad8dc0cc1df2@172.20.5.129"
        ],
        "replicas" => 2
      }
    })
  end

  # example_app that afternoon: ENOSPC on ONE ingest VM, and 404s (no class).
  defp example_app_unrelated do
    [
      finding("mm-enospc", "example_app", %{
        metadata: %{
          "error_class" => "enospc",
          "hosts" => ["example_app_56ac954a5ffc@172.20.4.161"]
        }
      }),
      finding("mm-404", "example_app", %{
        rule_name: :repeated_identical_errors,
        metadata: %{"count" => 96}
      })
    ]
  end

  defp scored(observations) do
    by_ref = Map.new(observations, &{&1.ref, &1})

    observations
    |> Correlator.correlate(@graph)
    |> Enum.map(&Map.merge(&1, Scorer.score(&1, Enum.map(&1.members, fn r -> by_ref[r] end), @now)))
  end

  test "golden: the third_app nxdomain outage is ONE situation, rooted at the project, at least P2" do
    [s] = scored([sce_nxdomain() | example_app_unrelated()])

    assert s.rule == "shared_symptom"
    assert s.members == ["log_findings:third-nx"]
    assert s.root_entities == ["error:nxdomain", "project:third_app"]
    assert s.key == "shared_symptom:error:nxdomain,project:third_app"
    assert s.title == "third_app: `nxdomain` on 2 of 2 replica(s)"

    assert Correlator.why(s) == [
             "same error class `nxdomain` on 2 replica(s) of third_app — every replica"
           ]

    persistence = Enum.find(s.factors, &(&1["name"] == "persistence"))
    assert persistence["value"] == 1.0
    assert persistence["all_replicas"] == true
    assert persistence["floor"] == 28
    assert persistence["hours"] > 90

    assert s.band in ["P1", "P2"], "third_app outage scored #{s.score} (#{s.band})"
  end

  test "example_app's unrelated warning findings form no situation of their own" do
    assert scored(example_app_unrelated()) == []
  end

  test "a CRITICAL finding stands alone even without a rule linking it" do
    critical =
      finding("mm-spike", "example_app", %{
        rule_name: :error_rate_spike,
        severity: :critical,
        metadata: %{"ratio" => 29.5}
      })

    assert [%{rule: "single", members: ["log_findings:mm-spike"]}] =
             Correlator.correlate([critical], @graph)
  end

  test "2026-11-07 regression: a second project's single-VM nxdomain does NOT dilute third_app's every-replica one" do
    # example_app's unrelated nxdomain (ckan_unreachable, ilpo) on ONE ingest VM,
    # on server4 — a host third_app also runs on. It joined third_app's situation, which
    # became "2 projects, root fleet, all_replicas=false" and lost the P2 floor.
    mm_nx =
      finding("mm-nx", "example_app", %{
        updated_at: DateTime.shift(@now, minute: -5),
        metadata: %{"error_class" => "nxdomain", "hosts" => ["example_app_x@172.20.4.161"]}
      })

    situations = scored([sce_nxdomain(), mm_nx])

    assert [s] = situations
    assert s.members == ["log_findings:third-nx"]
    assert s.root_entities == ["error:nxdomain", "project:third_app"]
    assert Enum.find(s.factors, &(&1["name"] == "persistence"))["floor"] == 28
    assert s.band in ["P1", "P2"]
  end

  test "projects with SOME replicas affected join when their failing replicas share a host" do
    graph =
      EntityGraph.build([
        {"blog", "server4"},
        {"blog", "server5"},
        {"other_app", "server4"},
        {"other_app", "server5"},
        {"app_c", "server5"}
      ])

    blog =
      finding("blog-nx", "blog", %{
        metadata: %{"error_class" => "nxdomain", "hosts" => ["blog_x@172.20.4.100"]}
      })

    lf =
      finding("lf-nx", "other_app", %{
        metadata: %{"error_class" => "nxdomain", "hosts" => ["lf_x@172.20.4.149"]}
      })

    app_c =
      finding("appc5-nx", "app_c", %{
        metadata: %{"error_class" => "nxdomain", "hosts" => ["sce_x@172.20.5.135"]}
      })

    situations = Correlator.correlate([blog, lf, app_c], graph)

    host = Enum.find(situations, &("log_findings:blog-nx" in &1.members))
    assert host.members == ["log_findings:blog-nx", "log_findings:lf-nx"]
    assert host.root_entities == ["error:nxdomain", "server:server4"]
    # app_c's lone replica on server5 shares no host with them and is one replica: nothing.
    refute Enum.any?(situations, &("log_findings:appc5-nx" in &1.members))
  end

  test "host joins still need the members active within 30 min of each other" do
    graph =
      EntityGraph.build([
        {"blog", "server4"},
        {"blog", "server5"},
        {"other_app", "server4"},
        {"other_app", "server5"}
      ])

    blog =
      finding("blog-nx", "blog", %{
        metadata: %{"error_class" => "nxdomain", "hosts" => ["blog_x@172.20.4.100"]}
      })

    stale_lf =
      finding("lf-nx", "other_app", %{
        updated_at: DateTime.shift(@now, hour: -3),
        metadata: %{"error_class" => "nxdomain", "hosts" => ["lf_x@172.20.4.149"]}
      })

    assert Correlator.correlate([blog, stale_lf], graph) == []
  end

  test "persistence below 2h sets no floor; one replica of several is not 'every replica'" do
    young =
      finding("third-young", "third_app", %{
        detected_at: DateTime.shift(@now, minute: -30),
        metadata: %{
          "error_class" => "nxdomain",
          "hosts" => ["s@172.20.4.113", "s@172.20.5.129"]
        }
      })

    [s] = scored([young])
    p = Enum.find(s.factors, &(&1["name"] == "persistence"))
    refute Map.has_key?(p, "floor")
    # Whole hours (#296 review): 30 min in is still hour 0.
    assert p["value"] == 0.0
    assert p["hours"] == 0.0
  end

  test "server_of_host maps the fc-bridge address to its server" do
    assert Correlator.server_of_host("x_abc@172.20.5.129") == "server5"
    assert Correlator.server_of_host("172.20.4.113") == "server4"
    # Without data (B-2500's map), Topology alone cannot name a 10.10 cluster address.
    assert Correlator.server_of_host("ops_center@10.10.1.217") == nil
  end

  test "B-2500: an address outside the 10N convention resolves through the handed-in IP map" do
    ip_map = %{"10.10.1.168" => "server1", "172.20.10.9" => "server10"}

    assert Correlator.server_of_host("ops_center_c69f702e605d@10.10.1.168", ip_map) == "server1"
    assert Correlator.server_of_host("172.20.10.9", ip_map) == "server10"
    # Topology stays the fallback when the map has no entry for the address.
    assert Correlator.server_of_host("x@172.20.5.129", ip_map) == "server5"
  end

  test "B-2500: a cluster address resolves when the map rides in through the graph" do
    graph =
      EntityGraph.build(%{
        replicas: [{"ops_center", "server1"}],
        server_of_ip: %{"10.10.1.168" => "server1"}
      })

    obs =
      Correlator.log_finding_observation(
        %{
          id: "oc-nx",
          rule_name: :transport_error_class,
          project_slug: "ops_center",
          severity: :warning,
          message: "oc",
          detected_at: @now,
          updated_at: @now,
          metadata: %{
            "error_class" => "nxdomain",
            "hosts" => ["ops_center_c69f702e605d@10.10.1.168"]
          }
        },
        graph
      )

    assert "server:server1" in obs.entities
    refute Enum.any?(obs.entities, &String.starts_with?(&1, "unknown:"))
  end

  test "B-2500: an unknown IP counts as an unknown replica and the situation records it" do
    mixed =
      Correlator.log_finding_observation(%{
        id: "mixed",
        rule_name: :transport_error_class,
        project_slug: "blog",
        severity: :warning,
        message: "blog",
        detected_at: DateTime.shift(@now, minute: -10),
        updated_at: @now,
        metadata: %{
          "error_class" => "nxdomain",
          "hosts" => ["blog@172.20.4.100", "blog@203.0.113.9"]
        }
      })

    assert "server:server4" in mixed.entities
    assert "unknown:blog@203.0.113.9" in mixed.entities

    graph = EntityGraph.build([{"blog", "server4"}, {"blog", "server5"}])

    # The unresolvable replica counts toward the threshold: both of the
    # project's two replicas are affected, so the finding stands alone.
    [s] = Correlator.correlate([mixed], graph)

    assert s.rule == "shared_symptom"
    assert s.root_entities == ["error:nxdomain", "project:blog"]
    assert "unknown:blog@203.0.113.9" in s.entities
    assert s.title == "blog: `nxdomain` on 2 of 2 replica(s)"
  end
end
