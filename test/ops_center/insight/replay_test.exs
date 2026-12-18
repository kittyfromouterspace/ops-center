defmodule OpsCenter.Insight.ReplayTest do
  @moduledoc "B-2621: the situation replay — episodes, the board at a time, and scoring against incidents."
  use ExUnit.Case, async: true

  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Replay

  defp t(min), do: DateTime.shift(~U[2026-11-05 12:00:00Z], minute: min)

  defp sig(kind, id, min, entities \\ ["alert_type:pg_bouncer_pool_wedged", "server:server6"], facts \\ %{}) do
    %{
      kind: kind,
      source_ref: "alerts:#{id}",
      entities: entities,
      facts:
        Map.merge(
          %{
            "alert_type" => "pg_bouncer_pool_wedged",
            "severity" => "critical",
            "category" => "database"
          },
          facts
        ),
      observed_at: t(min)
    }
  end

  describe "episodes/1" do
    test "fired..resolved pairs per alert; a re-fire while open continues it; an unclosed one stays open" do
      eps =
        Replay.episodes([
          sig(:alert_fired, "a", 0),
          sig(:alert_fired, "a", 5),
          sig(:alert_resolved, "a", 20),
          sig(:alert_fired, "a", 60),
          sig(:alert_resolved, "b", 1),
          sig(:alert_fired, "c", 10)
        ])

      assert [{"alerts:a", 0, 20}, {"alerts:a", 60, nil}, {"alerts:c", 10, nil}] =
               eps
               |> Enum.map(
                 &{&1.ref, div(DateTime.diff(&1.start, t(0)), 60), &1.stop && div(DateTime.diff(&1.stop, t(0)), 60)}
               )
               |> Enum.sort()
    end
  end

  describe "the board at a time" do
    defp ep(id, start_min, stop_min, extra_entities \\ []) do
      s =
        sig(:alert_fired, id, start_min, [
          "alert_type:pg_bouncer_pool_wedged",
          "server:server6",
          "database:example_app" | extra_entities
        ])

      ep = %{ref: s.source_ref, start: s.observed_at, stop: stop_min && t(stop_min), signal: s}

      Map.put(
        ep,
        :observation,
        Replay.alert_observation(ep, %{
          message: "server6: PgBouncer WEDGED",
          metadata: %{"databases" => ["example_app"], "server" => "server6"}
        })
      )
    end

    defp data(episodes, findings \\ []) do
      %{
        alert_episodes: episodes,
        findings: findings,
        changes: [],
        graph:
          EntityGraph.build(%{
            replicas: [{"example_app", "server6"}],
            projects: [%{slug: "example_app", database_name: "example_app"}]
          }),
        projects: %{}
      }
    end

    test "an alert episode is on the board only while open; its row's message and metadata come along" do
      d = data([ep("a", 0, 30)])
      assert [s] = Replay.situations_at(d, t(10))
      assert s.title =~ "WEDGED"
      assert "database:example_app" in s.entities
      assert Replay.situations_at(d, t(30)) == []
    end

    test "a log finding stays open 15 min past resolution, 30 min past its last re-detection" do
      resolved = %{detected_at: t(0), updated_at: t(10), resolved_at: t(10)}
      open = %{detected_at: t(0), updated_at: t(10), resolved_at: nil}

      assert Replay.finding_open?(resolved, t(25))
      refute Replay.finding_open?(resolved, t(26))
      assert Replay.finding_open?(open, t(40))
      refute Replay.finding_open?(open, t(41))
      refute Replay.finding_open?(open, t(-1))
    end

    test "run/4 folds the steps into one timeline entry per situation key" do
      timeline = Replay.run(data([ep("a", 0, 30)]), t(0), t(60), 600)
      assert [entry] = Map.values(timeline)
      assert entry.first_seen == t(0)
      assert entry.last_seen == t(20)
    end
  end

  describe "evaluate/2" do
    # samples: [{minute, band}]; each step carries the same entities
    defp sit(key, entities, samples) do
      ents = MapSet.new(entities)
      ss = Enum.map(samples, fn {m, b} -> {t(m), b, ents} end)
      times = Enum.map(ss, &elem(&1, 0))

      {key,
       %{
         key: key,
         title: key,
         samples: ss,
         first_seen: Enum.min(times, DateTime),
         last_seen: Enum.max(times, DateTime)
       }}
    end

    defp inc(name, start, stop, match, expect \\ "P2"),
      do: %{name: name, ticket: "t", start: t(start), stop: t(stop), match: match, expect: expect}

    test "caught with minutes to band, missed, quiet noise, and P1s nobody explains" do
      timeline =
        Map.new([
          sit("wedge", ["alert_type:pg_bouncer_pool_wedged", "server:server6"], [
            {0, "P3"},
            {12, "P1"},
            {40, "P1"}
          ]),
          sit("raft", ["alert_type:patroni_member_unhealthy"], [{0, "P4"}, {30, "P4"}]),
          sit("stray", ["project:blog"], [{100, "P3"}, {110, "P1"}])
        ])

      incidents = [
        inc("wedge", 2, 50, [["alert_type:pg_bouncer_pool_wedged"]]),
        inc("raft", 0, 50, [["alert_type:patroni_member_unhealthy"]]),
        inc("storm", 0, 50, [["alert_type:host_critical_event"]], :noise)
      ]

      r = Replay.evaluate(timeline, incidents)
      by = Map.new(r.incidents, &{&1.name, &1})

      assert %{verdict: :caught, best_band: "P1", minutes_to_band: 10} = by["wedge"]
      assert %{verdict: :missed, best_band: "P4", minutes_to_band: nil} = by["raft"]
      assert %{verdict: :quiet} = by["storm"]
      assert {r.caught, r.missed} == {1, 1}
      assert r.false_p1_per_day == %{"2026-11-05" => 1}
      assert [%{key: "stray"}] = r.false_p1
    end

    test "a situation outside the incident window does not match it" do
      timeline =
        Map.new([sit("late", ["alert_type:pg_bouncer_pool_wedged"], [{70, "P1"}, {90, "P1"}])])

      assert [%{verdict: :missed, situations: 0}] =
               Replay.evaluate(timeline, [
                 inc("w", 0, 50, [["alert_type:pg_bouncer_pool_wedged"]])
               ]).incidents
    end

    test "reaching the band only after the incident is over is a miss; only in-window samples count" do
      timeline =
        Map.new([sit("slow", ["alert_type:pg_bouncer_pool_wedged"], [{0, "P3"}, {70, "P1"}])])

      assert [%{verdict: :missed, best_band: "P3"}] =
               Replay.evaluate(timeline, [
                 inc("w", 0, 50, [["alert_type:pg_bouncer_pool_wedged"]])
               ]).incidents
    end

    test "a band reached on ANOTHER night does not count for this incident" do
      timeline =
        Map.new([
          sit("night", ["alert_type:patroni_member_unhealthy"], [{0, "P2"}, {1440, "P4"}])
        ])

      assert [%{verdict: :missed, best_band: "P4"}] =
               Replay.evaluate(timeline, [
                 inc("d2", 1430, 1500, [["alert_type:patroni_member_unhealthy"]])
               ]).incidents
    end

    test "a re-fire while an episode is open does not reset its start" do
      [ep] = Replay.episodes([sig(:alert_fired, "a", 0), sig(:alert_fired, "a", 30)])
      assert ep.start == t(0)
    end

    test "the curated incidents are well-formed" do
      for i <- OpsCenter.Insight.Replay.Incidents.all() do
        assert is_binary(i.name) and is_binary(i.ticket)
        assert DateTime.before?(i.start, i.stop), i.name
        assert i.match != [] and Enum.all?(i.match, &(is_list(&1) and &1 != [])), i.name
        assert i.expect in ["P1", "P2", "P3", :noise], i.name
      end
    end
  end
end
