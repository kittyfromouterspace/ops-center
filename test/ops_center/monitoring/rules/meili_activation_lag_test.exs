defmodule OpsCenter.Monitoring.Rules.MeiliActivationLagTest do
  @moduledoc """
  B-833 — the received→adopted gap must alert, and must not duplicate
  `MeiliServingStale`.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.MeiliActivationLag

  # The pre-B-1959 controller default (10 min). Most cases below were written
  # against it; the B-1959 4 h default has its own describe block.
  @threshold 600_000

  # transport_max_staleness_ms, the force-ship budget (2 h).
  @budget 7_200_000

  defp row(attrs) do
    Map.merge(
      %{
        server_name: "server4",
        meili_role: :serving,
        received_hwm: nil,
        adopted_hwm: nil,
        doc_count: 0,
        is_indexing: false
      },
      Map.new(attrs)
    )
  end

  # Build a serving row whose received hwm is `lag_ms` newer than adopted.
  defp lagging(lag_ms, server \\ "server4") do
    adopted = 1_785_000_000_000
    row(server_name: server, adopted_hwm: "#{adopted}", received_hwm: "#{adopted + lag_ms}")
  end

  # B-1061 made the cadence floor an explicit input. `0` means "no cadence
  # floor", under which the warn band is its 20-min minimum — at a 10-min
  # threshold exactly the pre-B-1959 `3 * threshold` — so every assertion below
  # keeps the meaning it was written with, and the cadence behaviour is
  # exercised on its own further down rather than smeared through the whole file.
  defp findings_for(rows, threshold, ship_interval \\ 0, budget \\ @budget),
    do: MeiliActivationLag.findings_for(rows, threshold, ship_interval, budget)

  describe "findings_for/4" do
    test "silent at the controller's own threshold — that is a normal roll trigger" do
      # The activation controller rolls a host when lag exceeds this boundary.
      # Alerting here would fire on every healthy cycle.
      assert findings_for([lagging(@threshold)], @threshold) == []
    end

    test "silent just under the warn multiple" do
      assert findings_for([lagging(3 * @threshold)], @threshold) == []
    end

    test "warns past 3x the threshold" do
      [f] = findings_for([lagging(3 * @threshold + 1)], @threshold)
      assert f.severity == :warning
      assert f.scope_key == "server4"
    end

    test "the 2026-07-30 case — 44 min lag against a 10 min threshold — alerts" do
      # phase=gate_out server=server5 lag_ms=2641780 threshold_ms=600000.
      # This is the observation the ticket was filed on; it must not be silent.
      [f] = findings_for([lagging(2_641_780, "server5")], @threshold)

      assert f.severity == :warning
      assert f.scope_key == "server5"
      assert f.metadata["lag_ms"] == 2_641_780
      assert f.metadata["lag_minutes"] == 44.0
      assert f.message =~ "44.0 min newer"
    end

    test "critical past the threshold plus the 2h force-ship budget" do
      assert [%{severity: :warning}] = findings_for([lagging(@threshold + @budget)], @threshold)
      [f] = findings_for([lagging(@threshold + @budget + 1)], @threshold)
      assert f.severity == :critical
    end

    test "thresholds track the controller's config, not hardcoded minutes" do
      # Same lag, different controller threshold -> a different verdict. Retuning
      # the controller must retune the alert with it.
      lag = 45 * 60_000

      # 30 min threshold: warn at 50 min, so 45 min is a normal roll.
      assert findings_for([lagging(lag)], 3 * @threshold) == []

      # 10 min threshold: warn at 30 min, so the same lag breaches.
      [f] = findings_for([lagging(lag)], @threshold)
      assert f.severity == :warning

      # A smaller force-ship budget escalates the same lag.
      [g] = findings_for([lagging(lag)], @threshold, 0, 30 * 60_000)
      assert g.severity == :critical
    end
  end

  describe "rows that carry no measurable gap" do
    test "the build row is never evaluated — it has nothing to promote" do
      build =
        row(
          server_name: "server7",
          meili_role: :build,
          adopted_hwm: "1",
          received_hwm: "999999999"
        )

      assert findings_for([build], @threshold) == []
    end

    test "a host that has adopted nothing yet is skipped, not alerted" do
      # Pre-cutover or a feed gap. Alerting on absent data would fire on every
      # fresh deploy; MeiliServingStale owns the 'serving something ancient' case.
      r = row(received_hwm: "1785000000000", adopted_hwm: nil)
      assert findings_for([r], @threshold) == []
    end

    test "a host that has received nothing is skipped — that is transport's problem" do
      # Nothing landed, so there is no promotion failure to report. MeiliShipFailing
      # and MeiliServingStale cover a stalled ship.
      r = row(received_hwm: nil, adopted_hwm: "1785000000000")
      assert findings_for([r], @threshold) == []
    end

    test "pre-epoch (non-numeric) hwms are unmeasurable, not guessed" do
      r = row(received_hwm: "legacy-snap", adopted_hwm: "1785000000000")
      assert findings_for([r], @threshold) == []
    end

    test "adopted AHEAD of received clamps to zero rather than going negative" do
      adopted = 1_785_000_000_000
      r = row(adopted_hwm: "#{adopted}", received_hwm: "#{adopted - 999_999}")
      assert findings_for([r], @threshold) == []
    end

    test "a nonsensical threshold yields no findings rather than dividing by it" do
      assert findings_for([lagging(99_999_999)], 0) == []
    end
  end

  describe "the ship-cadence floor (B-1061)" do
    # The fleet's observed cadence when this shipped: snapshots ~32 min apart,
    # against a 10 min activation threshold.
    @cadence 2_100_000
    @one_snapshot_behind 1_919_235

    test "a host one snapshot behind is SILENT — that is the healthy cycle, not lag" do
      # The live 2026-08-11 server5 row, to the millisecond. Under the old floor
      # (3 x 10 min = 30 min) this fired; a 32 min gap is one snapshot, and one
      # snapshot behind is what every serving host is for part of every cycle.
      assert findings_for([lagging(@one_snapshot_behind, "server5")], @threshold, @cadence) == []
    end

    test "server4's fire three hours earlier is silent for the same reason" do
      assert findings_for([lagging(1_920_371, "server4")], @threshold, @cadence) == []
    end

    test "two snapshots behind DOES warn — the promotion is genuinely not keeping up" do
      [f] = findings_for([lagging(2 * @one_snapshot_behind, "server5")], @threshold, @cadence)
      assert f.severity == :warning
    end

    test "the floor is cadence + activation threshold, and reported in metadata" do
      [f] = findings_for([lagging(99 * @threshold)], @threshold, @cadence)

      assert f.metadata["ship_interval_ms"] == @cadence
      assert f.metadata["warn_threshold_ms"] == @cadence + @threshold
      assert f.message =~ "warning > 45.0 min"
    end

    test "a tiny cadence cannot collapse the floor onto the activation threshold" do
      # The band never narrows below 20 min: at a 1-minute cadence the floor
      # would otherwise be 11 min, close enough to the activation threshold that
      # every roll would breach. At a 10-min threshold that is the old 3x.
      assert MeiliActivationLag.warn_threshold_ms(@threshold, 60_000) == @threshold + 20 * 60_000
      assert MeiliActivationLag.warn_threshold_ms(@threshold, 60_000) == 3 * @threshold
    end

    test "the critical boundary is untouched by the cadence" do
      # 2h is transport_max_staleness_ms — a budget that means something on its
      # own, and the backstop for whatever the warn floor now lets past.
      [f] = findings_for([lagging(@threshold + @budget + 1)], @threshold, @cadence)
      assert f.severity == :critical
      assert f.metadata["crit_threshold_ms"] == @threshold + @budget
    end
  end

  describe "a 4 h activation threshold (B-1959)" do
    @four_h 14_400_000
    @cadence35 2_100_000

    test "one snapshot past the roll trigger is the healthy cycle, so silent" do
      assert findings_for([lagging(@four_h + @cadence35 - 60_000)], @four_h, @cadence35) == []
    end

    test "warns one ship interval past the trigger, not at 3x (12 h)" do
      assert MeiliActivationLag.warn_threshold_ms(@four_h, @cadence35) == @four_h + @cadence35
      [f] = findings_for([lagging(5 * 3_600_000)], @four_h, @cadence35)
      assert f.severity == :warning
    end

    test "critical at the trigger plus the force-ship budget (6 h), not at 12x (48 h)" do
      [f] = findings_for([lagging(6 * 3_600_000 + 1)], @four_h, @cadence35)
      assert f.severity == :critical
      assert f.metadata["crit_threshold_ms"] == @four_h + @budget
    end

    test "the critical boundary never sits under the warn floor" do
      # A budget shorter than the cadence band would otherwise invert them.
      assert MeiliActivationLag.crit_threshold_ms(@four_h, @cadence35, 60_000) ==
               MeiliActivationLag.warn_threshold_ms(@four_h, @cadence35)
    end
  end

  describe "separation from MeiliServingStale (B-454)" do
    test "fires in the window MeiliServingStale cannot see" do
      # The whole reason this rule exists. MeiliServingStale warns at 8h of
      # corpus AGE. A host that received a snapshot 44 min newer than the one it
      # serves has a fresh corpus by that measure and is invisible to it.
      lag = 2_641_780
      assert lag < 8 * 3_600_000, "precondition: well under MeiliServingStale's warn threshold"

      [f] = findings_for([lagging(lag)], @threshold)
      assert f.severity == :warning
    end

    test "one finding per breaching serving host" do
      findings =
        findings_for(
          [
            lagging(99 * @threshold, "server4"),
            lagging(99 * @threshold, "server5"),
            row(server_name: "server7", meili_role: :build)
          ],
          @threshold
        )

      assert findings |> Enum.map(& &1.scope_key) |> Enum.sort() == ["server4", "server5"]
    end
  end
end
