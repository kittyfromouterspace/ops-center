defmodule OpsCenter.Insight.CorrelatorTest do
  @moduledoc """
  B-2480: the correlator partitions the open board into explainable situations.

  The golden case is the real prod board of 2026-11-04 (41 open alerts), frozen
  in `test/support/fixtures/insight/board_2026_11_04.json`. Observations are built
  through `Correlator.observation/1`, i.e. through the same
  `Signals.alert_entities/2` prod tagging uses, so the fixture cannot drift from
  what the job sees.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Signals

  @board "test/support/fixtures/insight/board_2026_11_04.json"
         |> File.read!()
         |> Jason.decode!()
         |> Map.fetch!("alerts")

  defp board_observations, do: Enum.map(@board, &Correlator.observation/1)

  defp situation_with(situations, ref), do: Enum.find(situations, &(ref in &1.members))

  describe "golden: the 2026-11-04 board" do
    setup do
      %{situations: Correlator.correlate(board_observations(), EntityGraph.empty())}
    end

    test "every alert lands in exactly one situation", %{situations: situations} do
      members = Enum.flat_map(situations, & &1.members)

      assert length(members) == length(@board)
      assert Enum.uniq(members) == members
    end

    test "each advisory's alerts collapse into ONE situation, blast radius = project count", %{
      situations: situations
    } do
      by_advisory =
        @board
        |> Enum.flat_map(fn a -> Enum.map(Signals.advisory_ids(a["metadata"]), &{&1, a}) end)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      # The fixture really is the board described in B-2480's problem statement.
      assert length(by_advisory["EEF-CVE-2026-111101"]) == 3
      assert length(by_advisory["EEF-CVE-2026-117645"]) == 3
      assert length(by_advisory["EEF-CVE-2026-110826"]) == 3

      for {advisory, alerts} <- by_advisory do
        refs = Enum.map(alerts, &"alerts:#{&1["id"]}")
        holders = refs |> Enum.map(&situation_with(situations, &1)) |> Enum.uniq()

        assert [situation] = holders, "#{advisory} split across #{length(holders)} situations"

        projects = alerts |> Enum.map(& &1["owner_slug"]) |> Enum.reject(&is_nil/1) |> Enum.uniq()

        assert situation.blast_radius == length(projects),
               "#{advisory}: blast #{situation.blast_radius}"
      end
    end

    test "the bandit memory CVE is one situation across fusebox, ops_center and third_app",
         %{situations: situations} do
      s = Enum.find(situations, &(&1.key == "same_advisory:advisory:EEF-CVE-2026-111101"))

      assert s.projects == ["fusebox", "ops_center", "third_app"]
      assert s.blast_radius == 3
      assert s.rule == "same_advisory"
      assert s.root_entities == ["advisory:EEF-CVE-2026-111101"]
      assert Correlator.why(s) == ["same advisory EEF-CVE-2026-111101"]

      # `why/1` reads a persisted row (string-keyed evidence) the same way.
      persisted = %{
        s
        | evidence: Enum.map(s.evidence, &Map.new(&1, fn {k, v} -> {to_string(k), v} end))
      }

      assert Correlator.why(persisted) == ["same advisory EEF-CVE-2026-111101"]
    end

    test "41 alerts become 30 situations: 7 advisory groups absorb 11 alerts", %{
      situations: situations
    } do
      assert length(situations) == 30
      assert Enum.count(situations, &(&1.rules == ["same_advisory"])) == 7
    end

    test "an ungrouped alert is a single situation that says so", %{situations: situations} do
      spike = Enum.find(@board, &(&1["alert_type"] == "error_rate_spike"))
      s = situation_with(situations, "alerts:#{spike["id"]}")

      assert s.rules == ["single"]
      assert s.members == ["alerts:#{spike["id"]}"]
      assert Correlator.why(s) == ["single alert — no rule linked it to another"]
    end

    test "correlation is deterministic: same input, same keys in the same order" do
      a = Correlator.correlate(board_observations(), EntityGraph.empty())
      b = Correlator.correlate(Enum.reverse(board_observations()), EntityGraph.empty())

      assert Enum.map(a, & &1.key) == Enum.map(b, & &1.key)
    end
  end

  describe "host_fanout" do
    @t0 ~U[2026-11-04 08:00:00Z]

    defp obs(id, attrs) do
      Correlator.observation(
        Map.merge(
          %{
            id: id,
            alert_type: "x",
            severity: "warning",
            message: id,
            metadata: %{},
            first_failed_at: @t0
          },
          attrs
        )
      )
    end

    setup do
      graph =
        EntityGraph.build([
          {"blog", "server4"},
          {"example_app", "server4"},
          {"blog", "server5"},
          {"app_c", "server5"}
        ])

      root =
        obs("root", %{
          alert_type: "disk_high",
          service_name: "server4",
          category: "capacity",
          metadata: %{"server" => "server4"}
        })

      hit =
        obs("hit", %{
          alert_type: "error_rate_spike",
          category: "application",
          owner_slug: "example_app",
          first_failed_at: DateTime.shift(@t0, minute: 10)
        })

      late =
        obs("late", %{
          alert_type: "error_rate_spike",
          category: "application",
          owner_slug: "blog",
          first_failed_at: DateTime.shift(@t0, hour: 2)
        })

      elsewhere =
        obs("elsewhere", %{
          alert_type: "error_rate_spike",
          category: "application",
          owner_slug: "app_c",
          first_failed_at: DateTime.shift(@t0, minute: 5)
        })

      pending =
        obs("pending", %{
          alert_type: "host_updates_pending",
          service_name: "server5",
          category: "host_updates",
          metadata: %{"server" => "server5"}
        })

      %{situations: Correlator.correlate([root, hit, late, elsewhere, pending], graph)}
    end

    test "a host problem and a later symptom on a hosted project are one situation, rooted at the host",
         %{situations: situations} do
      s = situation_with(situations, "alerts:root")

      assert s.members == ["alerts:hit", "alerts:root"]
      assert s.rule == "host_fanout"
      assert s.root_entities == ["server:server4"]
      assert s.key == "host_fanout:server:server4"

      assert [
               %{
                 rule: "host_fanout",
                 from: "alerts:root",
                 to: "alerts:hit",
                 numbers: %{"server" => "server4", "lag_s" => 600}
               }
             ] =
               s.evidence

      assert Correlator.why(s) == [
               "host server4 problem precedes a symptom on a project it hosts (lag 600s)"
             ]
    end

    test "outside the window, on another host, or rooted in a pending-update host: not grouped",
         %{situations: situations} do
      assert situation_with(situations, "alerts:late").rules == ["single"]
      assert situation_with(situations, "alerts:elsewhere").rules == ["single"]
      assert situation_with(situations, "alerts:pending").rules == ["single"]
    end
  end
end
