defmodule OpsCenter.Monitoring.ReconcilerDivergenceDetectorTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.ReconcilerDivergenceDetector, as: Detector
  alias OpsCenter.Monitoring.Rules.ReconcilerDivergence

  @key {"p1", "s1"}
  # > @disagreement_threshold_ms (120_000) ago.
  @stale_start ~U[2026-06-23 00:00:00Z]
  @now ~U[2026-06-23 00:05:00Z]

  defp pair(loop, shadow), do: %{loop: {loop, nil, @now}, shadow_run: {shadow, nil, @now}}
  defp acc(disagreements \\ %{}, alerted \\ MapSet.new()), do: {disagreements, alerted, []}

  describe "classify_pair/5 — agreement and incomplete data" do
    test "agreeing pair clears tracking and never fires" do
      seeded = acc(%{@key => @stale_start}, MapSet.new([@key]))

      assert {dis, alerted, []} =
               Detector.classify_pair(@key, pair(:converged, :converged), false, @now, seeded)

      refute Map.has_key?(dis, @key)
      refute MapSet.member?(alerted, @key)
    end

    test "a pair seen from only one source is ignored" do
      one_sided = %{loop: {:apply_config, nil, @now}}
      assert {%{}, alerted, []} = Detector.classify_pair(@key, one_sided, false, @now, acc())
      assert MapSet.size(alerted) == 0
    end
  end

  describe "classify_pair/5 — stable disagreement still fires (regression guard)" do
    test "disagreement past the threshold on a non-swapping pair emits a finding" do
      seeded = acc(%{@key => @stale_start})

      assert {dis, alerted, [finding]} =
               Detector.classify_pair(@key, pair(:apply_config, :converged), false, @now, seeded)

      assert finding.rule_module == ReconcilerDivergence
      assert finding.scope_key == @key
      assert Map.has_key?(dis, @key)
      assert MapSet.member?(alerted, @key)
    end

    test "a fresh disagreement (< threshold) accrues but does not yet fire" do
      assert {dis, alerted, []} =
               Detector.classify_pair(@key, pair(:apply_config, :converged), false, @now, acc())

      # Clock started now; nothing fired yet.
      assert Map.get(dis, @key) == @now
      assert MapSet.size(alerted) == 0
    end

    test "already-alerted disagreement does not re-fire (no spam)" do
      seeded = acc(%{@key => @stale_start}, MapSet.new([@key]))

      assert {_dis, _alerted, []} =
               Detector.classify_pair(@key, pair(:apply_config, :converged), false, @now, seeded)
    end
  end

  describe "classify_pair/5 — B-368 swap suppression" do
    test "a swapping pair is suppressed even past the threshold, and its clock resets" do
      # Same stale, fire-worthy disagreement as the regression test above — but
      # mid-swap, so it must NOT fire and the disagreement clock must clear.
      seeded = acc(%{@key => @stale_start}, MapSet.new([@key]))

      assert {dis, alerted, []} =
               Detector.classify_pair(@key, pair(:apply_config, :converged), true, @now, seeded)

      refute Map.has_key?(dis, @key)
      refute MapSet.member?(alerted, @key)
    end
  end

  describe "classify_pair/5 — B-1063 rolling-gate suppression" do
    # The live shape, twice on 2026-08-11: the Loop holds the replica behind the
    # rolling gate while an earlier peer swaps, the ShadowRun has no such gate
    # and computes the ungated decision. `swapping?` is FALSE here — the swap
    # belongs to the peer, not to this pair, which is exactly why B-368's
    # deflection let these through and paged.
    test "a rolling-gate hold is suppressed even past the threshold, and its clock resets" do
      seeded = acc(%{@key => @stale_start}, MapSet.new([@key]))

      assert {dis, alerted, []} =
               Detector.classify_pair(
                 @key,
                 pair(:await_rolling_peer, :swap_start_new),
                 false,
                 @now,
                 seeded
               )

      refute Map.has_key?(dis, @key)
      refute MapSet.member?(alerted, @key)
    end

    # 2026-10-10..21: one alert stayed active 11 days on this shape. Only the
    # Loop's unplace guard produces `:await_unplace_safe`.
    test "an unplace hold is a loop-only hold too" do
      seeded = acc(%{@key => @stale_start}, MapSet.new([@key]))

      assert {dis, alerted, []} =
               Detector.classify_pair(
                 @key,
                 pair(:await_unplace_safe, :converged),
                 false,
                 @now,
                 seeded
               )

      refute Map.has_key?(dis, @key)
      refute MapSet.member?(alerted, @key)
    end

    test "the other :await_* decisions are NOT suppressed — both paths compute those" do
      seeded = acc(%{@key => @stale_start})

      assert {_dis, _alerted, [finding]} =
               Detector.classify_pair(
                 @key,
                 pair(:await_deploy_settle, :converged),
                 false,
                 @now,
                 seeded
               )

      assert finding.rule_module == ReconcilerDivergence
    end

    # The suppression keys on the LOOP's decision, because the gate is the
    # loop's. A shadow reporting `:await_rolling_peer` would mean something has
    # changed structurally and is worth hearing about.
    test "the same decision on the shadow side does not suppress" do
      seeded = acc(%{@key => @stale_start})

      assert {_dis, _alerted, [_finding]} =
               Detector.classify_pair(
                 @key,
                 pair(:swap_start_new, :await_rolling_peer),
                 false,
                 @now,
                 seeded
               )
    end
  end

  describe "agreeing_keys — the resolution sweep" do
    test "a loop-only hold counts as agreeing, so its old alert resolves" do
      now = DateTime.utc_now()

      decisions = %{
        {"p1", "s1"} => %{
          loop: {:await_unplace_safe, nil, now},
          shadow_run: {:converged, nil, now}
        },
        {"p2", "s2"} => %{loop: {:converged, nil, now}, shadow_run: {:converged, nil, now}},
        {"p3", "s3"} => %{
          loop: {:await_deploy_settle, nil, now},
          shadow_run: {:converged, nil, now}
        },
        {"p4", "s4"} => %{loop: {:converged, nil, now}}
      }

      assert decisions |> Detector.agreeing_keys() |> Enum.sort() == [{"p1", "s1"}, {"p2", "s2"}]
    end
  end

  describe "vanished pairs" do
    test "an open alert whose pair nobody decides on any more is resolvable" do
      now = DateTime.utc_now()

      decisions = %{
        {"p1", "s1"} => %{loop: {:converged, nil, now}, shadow_run: {:converged, nil, now}}
      }

      assert Detector.vanished_keys([{"p1", "s1"}, {"gone", "s6"}], decisions) == [{"gone", "s6"}]
    end

    test "nothing counts as vanished until the detector has warmed up" do
      now = DateTime.utc_now()
      refute Detector.warmed_up?(DateTime.shift(now, minute: -1), now)
      assert Detector.warmed_up?(DateTime.shift(now, second: -601), now)
      refute Detector.warmed_up?(nil, now)
    end
  end
end
