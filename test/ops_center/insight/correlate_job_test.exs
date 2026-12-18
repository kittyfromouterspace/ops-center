defmodule OpsCenter.Insight.CorrelateJobTest do
  @moduledoc """
  B-2480: the writer keeps ONE row per situation across runs, reopens a resolved
  one, never reopens a dismissed one, and resolves what the board no longer
  produces.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Insight.CorrelateJob
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Situation

  defp advisory_alert(scope, advisory) do
    Alert.upsert_for_service!(
      %{
        service_name: scope,
        alert_type: :dep_vulnerable,
        severity: :warning,
        status: :active,
        message: "#{scope} has #{advisory}",
        metadata: %{"ghsa_id" => advisory}
      },
      authorize?: false
    )
  end

  defp run!, do: {:ok, _} = CorrelateJob.run(graph: EntityGraph.empty())

  defp situations, do: Ash.read!(Situation, authorize?: false)

  test "re-running upserts the same situation instead of duplicating it" do
    advisory_alert("blog/bandit@1.13.1", "GHSA-1")
    advisory_alert("ops_center/bandit@1.13.1", "GHSA-1")

    run!()
    run!()
    run!()

    assert [
             %{
               key: "same_advisory:advisory:GHSA-1",
               status: :open,
               members: members,
               member_count: 2
             }
           ] = situations()

    assert length(members) == 2
  end

  test "a situation the board no longer produces is resolved, and reopens if it comes back" do
    a = advisory_alert("blog/bandit@1.13.1", "GHSA-1")
    b = advisory_alert("ops_center/bandit@1.13.1", "GHSA-1")
    run!()

    Alert.resolve!(a, authorize?: false)
    Alert.resolve!(b, authorize?: false)
    run!()

    assert [%{status: :resolved, resolved_at: %DateTime{}}] = situations()

    advisory_alert("blog/bandit@1.13.1", "GHSA-1")
    advisory_alert("ops_center/bandit@1.13.1", "GHSA-1")
    run!()

    assert [%{status: :open}] = situations()
  end

  test "a dismissed situation stays dismissed while its members refresh" do
    advisory_alert("blog/bandit@1.13.1", "GHSA-1")
    advisory_alert("ops_center/bandit@1.13.1", "GHSA-1")
    run!()

    [s] = situations()
    Situation.refresh!(s, %{status: :dismissed}, authorize?: false)

    advisory_alert("app_c/bandit@1.13.1", "GHSA-1")
    run!()

    assert [%{status: :dismissed, members: members}] = situations()
    assert length(members) == 3
  end

  test "an alert open before the signal store gets one seeded alert_fired signal, once" do
    require Ash.Query

    alert = advisory_alert("blog/bandit@1.13.1", "GHSA-1")

    run!()
    run!()

    assert [signal] =
             OpsCenter.Insight.Signal
             |> Ash.Query.filter(kind == :alert_fired)
             |> Ash.read!(authorize?: false)

    assert signal.source_ref == "alerts:#{alert.id}"
    assert signal.facts["seeded"] == true
  end

  test "a run that would change only last_seen_at writes nothing" do
    advisory_alert("blog/bandit@1.13.1", "GHSA-1")
    advisory_alert("ops_center/bandit@1.13.1", "GHSA-1")

    {:ok, %{created: 1}} = CorrelateJob.run(graph: EntityGraph.empty())
    [before] = situations()

    {:ok, counts} = CorrelateJob.run(graph: EntityGraph.empty())
    [after_run] = situations()

    assert counts.unchanged == 1 and counts.refreshed == 0
    assert after_run.updated_at == before.updated_at
    assert after_run.last_seen_at == before.last_seen_at

    advisory_alert("app_c/bandit@1.13.1", "GHSA-1")
    {:ok, counts} = CorrelateJob.run(graph: EntityGraph.empty())

    assert counts.refreshed == 1
    assert [%{member_count: 3}] = situations()
  end

  defp set_verdicts!(situation, verdicts) do
    situation
    |> Ash.Changeset.for_update(:record_verdict, verdicts)
    |> Ash.update!(authorize?: false)
  end

  test "a re-key caused by a NEW alert joining is re-triaged: nothing is inherited" do
    advisory_alert("blog/bandit@1.13.1", "GHSA-1")
    run!()

    [single] = situations()
    assert single.rule == "single"
    set_verdicts!(single, %{disposition: "noise", shadow_disposition: "noise"})

    # A second project on the same advisory: new evidence joined the problem.
    advisory_alert("ops_center/bandit@1.13.1", "GHSA-1")
    run!()

    grouped = Situation.by_key!("same_advisory:advisory:GHSA-1", authorize?: false)
    assert grouped.disposition == nil
    assert grouped.shadow_disposition == nil
    assert Ash.get!(Situation, single.id, authorize?: false).status == :resolved
  end

  test "a re-key with no new member (an alert left) inherits both verdicts" do
    graph = EntityGraph.build([{"blog", "server4"}])

    root =
      Alert.upsert_for_service!(
        %{
          service_name: "server4",
          alert_type: :disk_high,
          category: :capacity,
          severity: :critical,
          status: :active,
          first_failed_at: DateTime.utc_now(),
          message: "server4 disk full",
          metadata: %{"server" => "server4"}
        },
        authorize?: false
      )

    Alert.upsert_for_service!(
      %{
        service_name: "blog",
        alert_type: :error_rate_spike,
        category: :application,
        severity: :warning,
        status: :active,
        first_failed_at: DateTime.utc_now(),
        message: "blog errors",
        metadata: %{"project_slug" => "blog"}
      },
      authorize?: false
    )

    {:ok, _} = CorrelateJob.run(graph: graph)
    fanout = Situation.by_key!("host_fanout:server:server4", authorize?: false)
    set_verdicts!(fanout, %{disposition: "true_positive", shadow_disposition: "known"})

    # The host recovers; the symptom alone is a single under a new key.
    Alert.resolve!(root, authorize?: false)
    {:ok, _} = CorrelateJob.run(graph: graph)

    [symptom] = Enum.filter(situations(), &(&1.status == :open))
    assert symptom.rule == "single"
    assert symptom.disposition == "true_positive"
    assert symptom.shadow_disposition == "known"
  end

  test "an unrelated new situation inherits nothing, even while a dispositioned one vanishes" do
    a = advisory_alert("blog/bandit@1.13.1", "GHSA-1")
    run!()
    [single] = situations()

    set_verdicts!(single, %{disposition: "noise"})

    # Same run: the dispositioned situation vanishes and an unrelated one appears.
    Alert.resolve!(a, authorize?: false)
    advisory_alert("blog/ash@3.37.1", "GHSA-2")
    run!()

    other = Enum.find(situations(), &(&1.id != single.id))
    assert other.disposition == nil
    assert Ash.get!(Situation, single.id, authorize?: false).status == :resolved
  end

  describe "B-2491: log findings as observations" do
    defp log_finding!(attrs) do
      OpsCenter.Domain.LogFinding
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            rule_name: :transport_error_class,
            scope_key: "svc/nxdomain",
            severity: :critical,
            message: "svc: nxdomain"
          },
          attrs
        ),
        authorize?: false
      )
      |> Ash.create!()
    end

    defp backdate!(finding, seconds) do
      t = DateTime.shift(DateTime.utc_now(), second: -seconds)

      OpsCenter.Repo.query!(
        "UPDATE log_findings SET updated_at = $1, detected_at = $1 WHERE id = $2",
        [
          DateTime.to_naive(t),
          Ecto.UUID.dump!(finding.id)
        ]
      )
    end

    test "an open, recently re-detected critical finding is a situation" do
      f = log_finding!(%{})
      run!()
      assert [%{members: [ref]}] = situations()
      assert ref == "log_findings:#{f.id}"
    end

    test "an open finding not re-detected for 30 min has gone quiet and is not observed" do
      f = log_finding!(%{})
      backdate!(f, 31 * 60)
      run!()
      assert situations() == []
    end

    test "a just-resolved finding is held (hysteresis), so one quiet window does not split the incident" do
      f = log_finding!(%{})
      run!()
      [s] = situations()

      f |> Ash.Changeset.for_update(:resolve, %{}) |> Ash.update!(authorize?: false)
      run!()

      assert [%{id: id, status: :open}] = situations()
      assert id == s.id
    end

    test "a log-finding situation's members resolve to citable signals, and a verdict on one is accepted" do
      f = log_finding!(%{})
      run!()
      [s] = situations()

      {:ok, bundle} = OpsCenter.Insight.Queries.get_situation(s.id, graph: EntityGraph.empty())
      assert [%{kind: :log_finding, source_ref: ref, id: signal_id}] = bundle.members
      assert ref == "log_findings:#{f.id}"

      assert {:ok, _} =
               OpsCenter.Insight.Dispositions.record(
                 %{
                   situation_id: s.id,
                   verdict: :true_positive,
                   root_entity: hd(s.entities),
                   cited_signal_ids: [signal_id]
                 },
                 %{email: "sage@agent"},
                 graph: EntityGraph.empty()
               )
    end

    test "a shared_symptom situation is not rewritten every minute (persistence is whole hours)" do
      graph = EntityGraph.build([{"svc", "server4"}, {"svc", "server5"}])

      log_finding!(%{
        severity: :warning,
        metadata: %{
          "service" => "svc",
          "error_class" => "nxdomain",
          "hosts" => ["svc_x@172.20.4.10", "svc_x@172.20.5.10"]
        }
      })

      t0 = DateTime.utc_now()
      {:ok, %{created: 1}} = CorrelateJob.run(graph: graph, now: t0)
      {:ok, counts} = CorrelateJob.run(graph: graph, now: DateTime.shift(t0, minute: 1))

      assert counts.unchanged == 1 and counts.refreshed == 0
    end

    test "an alert escalated from an observed finding is dropped, the finding kept" do
      f = log_finding!(%{})

      Alert.upsert_for_service!(
        %{
          service_name: "svc/nxdomain",
          alert_type: :transport_error_class,
          severity: :critical,
          status: :active,
          message: "escalated",
          metadata: %{"log_finding_id" => f.id}
        },
        authorize?: false
      )

      run!()
      assert [%{members: ["log_findings:" <> _]}] = situations()
    end
  end

  test "B-2493: a live alert claim on the situation's {project, category} marks it in_flight" do
    project = OpsCenter.Factory.create!(:project)

    Alert.upsert_for_service!(
      %{
        service_name: "#{project.slug}/bandit@1.13.1",
        alert_type: :dep_vulnerable,
        category: :dependencies,
        project_id: project.id,
        severity: :warning,
        status: :active,
        message: "bandit advisory",
        metadata: %{"ghsa_id" => "GHSA-1"}
      },
      authorize?: false
    )

    now = DateTime.utc_now()

    claim =
      OpsCenter.Domain.AlertClaim
      |> Ash.Changeset.for_create(:open, %{
        project_id: project.id,
        category: :dependencies,
        agent: "coding_agent",
        host: "fleet",
        claimant: "coding_agent@fleet",
        note: "phase=queued job=35981 — DepFixes: coder run queued",
        claimed_at: now,
        renewed_at: now,
        expires_at: DateTime.shift(now, hour: 1)
      })
      |> Ash.create!(authorize?: false)

    run!()

    assert [%{ownership: "in_flight", ownership_evidence: %{"claims" => [c]}, factors: factors}] =
             situations()

    assert c["id"] == claim.id and c["phase"] == "queued" and c["job"] == "35981"

    assert %{"state" => "in_flight", "multiplier" => 0.6} =
             Enum.find(factors, &(&1["name"] == "ownership"))
  end

  test "B-2493: user_facing reads Project.domains as well as Project.domain" do
    p =
      OpsCenter.Factory.create!(:project, %{
        domain: "internal-#{System.unique_integer([:positive])}.test",
        domains: ["api.example.org"]
      })

    q = OpsCenter.Factory.create!(:project, %{domain: "internal.test", domains: []})

    info = CorrelateJob.project_info()
    assert info[p.slug].user_facing == true
    assert info[q.slug].user_facing == false
  end

  test "perform/1 is a no-op when the correlator is switched off" do
    advisory_alert("blog/bandit@1.13.1", "GHSA-1")
    Application.put_env(:ops_center, :insight_correlator, false)
    on_exit(fn -> Application.delete_env(:ops_center, :insight_correlator) end)

    assert :ok = CorrelateJob.perform(%Oban.Job{})
    assert situations() == []
  end
end
