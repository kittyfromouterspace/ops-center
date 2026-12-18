defmodule OpsCenter.Insight.ChangeSignalsTest do
  @moduledoc """
  B-2479 follow-up: "what changed just before" — config / secret / binding
  writes become ChangeEvents (names only) and `:change` signals; deploys and
  builds are swept in; the `change_proximity` rule links a change to the
  anomaly that followed it.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Factory
  alias OpsCenter.Insight.ChangeEvent
  alias OpsCenter.Insight.Changes.EmitChange
  alias OpsCenter.Insight.ChangeSweep
  alias OpsCenter.Insight.CorrelateJob
  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Situation

  require Ash.Query

  defp changes, do: Signal |> Ash.Query.filter(kind == :change) |> Ash.read!(authorize?: false)
  defp events, do: Ash.read!(ChangeEvent, authorize?: false)

  describe "config / secret / binding writes" do
    test "a Project.config edit records the changed key NAMES, never the values" do
      project = Factory.create!(:project, %{config: %{"KEEP" => "same", "OLD" => "x"}})

      project
      |> Ash.Changeset.for_update(:update, %{config: %{"KEEP" => "same", "NEW" => "s3cr3t-value"}})
      |> Ash.update!(authorize?: false)

      assert [%{kind: :config, action: :update, project_slug: slug, subjects: ["NEW", "OLD"]}] =
               events()

      assert slug == project.slug

      assert [signal] = changes()
      assert signal.entities == ["project:#{project.slug}"]
      assert signal.facts["subjects"] == ["NEW", "OLD"]
      refute inspect(signal) =~ "s3cr3t-value"
      refute inspect(events()) =~ "s3cr3t-value"
    end

    test "a write that changes nothing watched records nothing" do
      project = Factory.create!(:project, %{config: %{"A" => "1"}})
      before = length(events())

      project
      |> Ash.Changeset.for_update(:update, %{config: %{"A" => "1"}})
      |> Ash.update!(authorize?: false)

      assert length(events()) == before
    end

    test "a secret write is one event per bound project, by service/key, never by value" do
      a = Factory.create!(:project)
      b = Factory.create!(:project)
      :ok = Secret.set_secret("svc", "API_KEY", "first-value", "test", authorize?: false)

      for p <- [a, b] do
        ContainerBinding
        |> Ash.Changeset.for_create(:create, %{
          project_id: p.id,
          project_slug: p.slug,
          env_var_name: "API_KEY",
          secret_service: "svc",
          secret_key: "API_KEY",
          is_active: true
        })
        |> Ash.create!(authorize?: false)
      end

      binding_events = Enum.filter(events(), &(&1.kind == :binding))
      assert Enum.sort(Enum.map(binding_events, & &1.project_slug)) == Enum.sort([a.slug, b.slug])
      assert Enum.all?(binding_events, &(&1.subjects == ["API_KEY"]))

      :ok = Secret.set_secret("svc", "API_KEY", "rotated-value", "test", authorize?: false)

      secret_events = Enum.filter(events(), &(&1.kind == :secret and &1.action == :update))
      assert Enum.sort(Enum.map(secret_events, & &1.project_slug)) == Enum.sort([a.slug, b.slug])
      assert Enum.all?(secret_events, &(&1.subjects == ["svc/API_KEY"]))
      refute inspect(changes()) =~ "rotated-value"
    end

    test "changed_keys/2 compares by name, both directions" do
      assert EmitChange.changed_keys(%{"a" => 1, "b" => 2}, %{"a" => 1, "b" => 3, "c" => 4}) == [
               "b",
               "c"
             ]

      assert EmitChange.changed_keys(nil, %{a: 1}) == ["a"]
      assert EmitChange.changed_keys(%{"a" => 1}, %{"a" => 1}) == []
    end
  end

  describe "ChangeSweep: deploys and builds" do
    setup do
      %{project: Factory.create!(:project), server: Factory.create!(:server)}
    end

    test "a swap attempt's start and end, and a ready build, each become one change signal", %{
      project: p,
      server: s
    } do
      attempt =
        SwapAttempt
        |> Ash.Changeset.for_create(:start, %{
          project_id: p.id,
          server_id: s.id,
          placement_name: "default",
          target_version: "abc123",
          previous_version: "old456"
        })
        |> Ash.create!(authorize?: false)

      SwapAttempt.end_attempt!(attempt, :converged, authorize?: false)

      BuildArtifact.create!(
        %{
          project_id: p.id,
          artifact_hash: "hash-#{System.unique_integer([:positive])}",
          source_ref: "deadbeef",
          status: :ready,
          build_finished_at: DateTime.utc_now()
        },
        authorize?: false
      )

      assert ChangeSweep.run() == 3
      assert ChangeSweep.run() == 0, "the sweep is idempotent"

      refs = changes() |> Enum.map(& &1.source_ref) |> Enum.sort()
      assert Enum.count(refs, &String.starts_with?(&1, "swap_attempts:")) == 2
      assert Enum.count(refs, &String.starts_with?(&1, "build_artifacts:")) == 1

      ended = Enum.find(changes(), &String.ends_with?(&1.source_ref, ":end"))
      assert ended.facts["outcome"] == "converged"
      assert "project:#{p.slug}" in ended.entities
      assert "server:#{s.name}" in ended.entities
    end
  end

  describe "change_proximity (pure)" do
    @t0 ~U[2026-11-04 08:00:00Z]

    defp obs(id, attrs) do
      Correlator.observation(
        Map.merge(
          %{
            id: id,
            alert_type: "error_rate_spike",
            category: "application",
            severity: "warning",
            message: id,
            metadata: %{},
            first_failed_at: @t0
          },
          attrs
        )
      )
    end

    defp change(id, entities, at), do: %{id: id, entities: entities, facts: %{"change" => "deploy"}, observed_at: at}

    setup do
      %{graph: EntityGraph.build([{"blog", "server4"}])}
    end

    test "a deploy 10 min before two anomalies on the project groups them, rooted at the change",
         %{graph: g} do
      deploy = change("c1", ["project:blog", "server:server4"], DateTime.shift(@t0, minute: -10))
      a = obs("a", %{owner_slug: "blog"})

      b =
        obs("b", %{
          owner_slug: "blog",
          alert_type: "http_5xx",
          category: "availability",
          first_failed_at: DateTime.shift(@t0, minute: 1)
        })

      [s] = Correlator.correlate([a, b], g, [deploy])

      assert s.rule == "change_proximity"
      assert s.key == "change_proximity:change:c1"
      assert s.root_entities == ["change:c1"]
      assert s.members == ["alerts:a", "alerts:b"]
      assert Enum.all?(s.evidence, &(&1.from == "signals:c1" and &1.numbers["via"] == "direct"))
      assert "deploy on project:blog 600s before (direct)" in Correlator.why(s)
    end

    test "a change on the HOST links to an anomaly on a project it runs (neighbour)", %{graph: g} do
      host_change = change("c2", ["server:server4"], DateTime.shift(@t0, minute: -5))

      [s] = Correlator.correlate([obs("a", %{owner_slug: "blog"})], g, [host_change])

      assert [%{numbers: %{"via" => "neighbour", "entity" => "server:server4", "lag_s" => 300}}] =
               s.evidence
    end

    test "too early, after the anomaly, unrelated, or not an anomaly: no link", %{graph: g} do
      changes = [
        change("early", ["project:blog"], DateTime.shift(@t0, hour: -1)),
        change("after", ["project:blog"], DateTime.shift(@t0, minute: 1)),
        change("elsewhere", ["project:app_c"], DateTime.shift(@t0, minute: -1))
      ]

      advisory =
        obs("adv", %{owner_slug: "blog", alert_type: "dep_vulnerable", category: "dependencies"})

      situations = Correlator.correlate([obs("a", %{owner_slug: "blog"}), advisory], g, changes)

      assert Enum.all?(situations, &(&1.rule == "single"))
    end
  end

  # B-2486: the 2026-11-04 shadow run's two over-links — a host alert whose
  # projects are all fan-out, and one artifact's signals churning the root.
  describe "B-2486: host fan-out reads as neighbour, one artifact one root" do
    @t0 ~U[2026-11-04 08:00:00Z]

    @fanout ~w(app_c blog example_app fusebox ops_center other_app build_agent)

    defp deploy(id, entities, facts, at), do: %{id: id, entities: entities, facts: facts, observed_at: at}

    defp spike(id, slug, at),
      do:
        Correlator.observation(%{
          id: id,
          alert_type: "error_rate_spike",
          service_name: slug,
          severity: "warning",
          category: "application",
          message: "#{slug} 5xx",
          metadata: %{},
          owner_slug: slug,
          first_failed_at: at
        })

    setup do
      host_alert =
        Correlator.observation(%{
          id: "host",
          alert_type: "host_storage_pressure",
          service_name: "server5",
          severity: "critical",
          category: "capacity",
          message: "server5 storage pressure",
          metadata: %{"server" => "server5"},
          # Attribution fans a host alert out to EVERY project it hosts; none
          # of them owns it.
          affected_slugs: @fanout,
          first_failed_at: @t0
        })

      %{host_alert: host_alert, graph: EntityGraph.build(for p <- @fanout, do: {p, "server5"})}
    end

    test "a deploy on one hosted project links to the host alert as a neighbour, titled by the host",
         %{host_alert: host_alert, graph: g} do
      deploy =
        deploy(
          "d1",
          ["project:example_app", "server:server5"],
          %{
            "change" => "deploy",
            "target_version" => "abc123def456"
          },
          DateTime.shift(@t0, minute: -10)
        )

      [s] = Correlator.correlate([host_alert], g, [deploy])

      assert s.rule == "change_proximity"
      assert s.key == "change_proximity:change:d1"
      assert s.root_entities == ["change:d1"]
      assert s.members == ["alerts:host"]
      assert [%{from: "signals:d1", to: "alerts:host"}] = s.evidence

      assert [%{numbers: %{"via" => "neighbour", "entity" => "server:server5", "lag_s" => 600}}] =
               s.evidence

      # the title names the host, not the 7 fanned-out projects
      assert s.title == "deploy on server5 before a host alert"
      assert Correlator.why(s) == ["deploy on server:server5 600s before (neighbour)"]
    end

    test "a build (project ref only) reaches the host alert through the graph's host hop",
         %{host_alert: host_alert, graph: g} do
      build =
        deploy(
          "b1",
          ["project:example_app"],
          %{"change" => "build", "artifact" => "abc123def456"},
          DateTime.shift(@t0, minute: -3)
        )

      [s] = Correlator.correlate([host_alert], g, [build])

      assert [%{numbers: %{"via" => "neighbour", "entity" => "server:server5"}}] = s.evidence
      assert s.title == "build on server5 before a host alert"
    end

    test "a project alert the deploy was FOR is still direct", %{graph: g} do
      symptom = spike("spike", "example_app", DateTime.shift(@t0, minute: 5))

      deploy =
        deploy(
          "d2",
          ["project:example_app", "server:server5"],
          %{
            "change" => "deploy",
            "target_version" => "abc123def456"
          },
          DateTime.shift(@t0, minute: -1)
        )

      [s] = Correlator.correlate([symptom], g, [deploy])

      assert [%{numbers: %{"via" => "direct", "entity" => "project:example_app"}}] = s.evidence
      assert s.title == "deploy on example_app shortly before 1 alert(s) on example_app"
    end

    test "build ready + swap start + swap end for one artifact are ONE change root", %{graph: g} do
      symptom = spike("spike", "blog", DateTime.shift(@t0, minute: 5))
      built_at = DateTime.shift(@t0, minute: -4)

      build =
        deploy(
          "b1",
          ["project:blog"],
          %{"change" => "build", "artifact" => "abc123def456"},
          built_at
        )

      swap_start =
        deploy(
          "s1",
          ["project:blog", "server:server4"],
          %{
            "change" => "deploy",
            "target_version" => "abc123def456",
            "phase" => "started"
          },
          DateTime.shift(built_at, second: 40)
        )

      swap_end =
        deploy(
          "s2",
          ["project:blog", "server:server4"],
          %{
            "change" => "deploy",
            "target_version" => "abc123def456",
            "phase" => "ended",
            "outcome" => "converged"
          },
          DateTime.shift(built_at, second: 90)
        )

      # first correlation run: only the build signal exists yet.
      [first] = Correlator.correlate([symptom], g, [build])
      assert first.key == "change_proximity:change:b1"

      # the sweep emits the swap pair (and a retried build) afterwards; the
      # situation keeps the same key and ONE root — the earliest signal.
      [second] = Correlator.correlate([symptom], g, [build, swap_start, swap_end])

      assert second.key == "change_proximity:change:b1"
      assert second.root_entities == ["change:b1"]
      assert second.evidence |> Enum.map(& &1.from) |> Enum.uniq() == ["signals:b1"]
      assert second.evidence |> Enum.map(& &1.to) |> Enum.uniq() == ["alerts:spike"]
    end

    test "a different artifact, or the same one past the window, is a root of its own", %{
      graph: g
    } do
      symptom = spike("spike", "blog", @t0)

      changes = [
        # same artifact again, 11 min after the first build: past the collapse
        # window, so it is a change of its own (still inside the 30 min link).
        deploy(
          "b3",
          ["project:blog"],
          %{"change" => "build", "artifact" => "abc123def456"},
          DateTime.shift(@t0, minute: -29)
        ),
        deploy(
          "b1",
          ["project:blog"],
          %{"change" => "build", "artifact" => "abc123def456"},
          DateTime.shift(@t0, minute: -18)
        ),
        # a build retry of a DIFFERENT artifact never shares a group
        deploy(
          "b2",
          ["project:blog"],
          %{"change" => "build", "artifact" => "def456abc123"},
          DateTime.shift(@t0, minute: -17)
        )
      ]

      [s] = Correlator.correlate([symptom], g, changes)

      assert Enum.sort(s.root_entities) == ["change:b1", "change:b2", "change:b3"]
      assert Enum.map(s.evidence, & &1.from) == ["signals:b2", "signals:b1", "signals:b3"]
    end

    test "config writes carry no version and never collapse", %{graph: g} do
      symptom = spike("spike", "blog", @t0)

      changes = [
        deploy(
          "c1",
          ["project:blog"],
          %{"change" => "config", "action" => "update", "subjects" => ["FLAG"]},
          DateTime.shift(@t0, minute: -16)
        ),
        deploy(
          "c2",
          ["project:blog"],
          %{"change" => "config", "action" => "update", "subjects" => ["OTHER"]},
          DateTime.shift(@t0, minute: -15)
        )
      ]

      [s] = Correlator.correlate([symptom], g, changes)

      assert Enum.sort(s.root_entities) == ["change:c1", "change:c2"]
      assert Enum.map(s.evidence, & &1.from) == ["signals:c2", "signals:c1"]
    end
  end

  test "end to end: the correlation job roots a spike at the config change before it" do
    project = Factory.create!(:project, %{config: %{"FLAG" => "off"}})

    project
    |> Ash.Changeset.for_update(:update, %{config: %{"FLAG" => "on"}})
    |> Ash.update!(authorize?: false)

    Alert.upsert_for_service!(
      %{
        service_name: project.slug,
        alert_type: :error_rate_spike,
        category: :application,
        severity: :warning,
        status: :active,
        first_failed_at: DateTime.shift(DateTime.utc_now(), minute: 2),
        message: "#{project.slug} error rate spiked",
        metadata: %{"project_slug" => project.slug}
      },
      authorize?: false
    )

    {:ok, _} = CorrelateJob.run(graph: EntityGraph.empty())

    assert [%{rule: "change_proximity", root_entities: ["change:" <> _]}] =
             Ash.read!(Situation, authorize?: false)
  end
end
