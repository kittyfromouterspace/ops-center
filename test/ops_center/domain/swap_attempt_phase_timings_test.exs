defmodule OpsCenter.Domain.SwapAttemptPhaseTimingsTest do
  @moduledoc """
  B-899: per-phase wall-clock accounting on a swap.

  These exist because the question "where does a swap's time actually go?" had
  no answer. `last_phase_at` holds only the current phase's start, so the moment
  a swap advances, the previous phase's duration is lost; and
  `reconciler_decisions` timestamps turned out to be the reconciler's polling
  cadence rather than work duration, so they cannot answer it either.

  The accumulator is pure and takes a changeset, so it is tested directly —
  no DB, no reconciler, no swap. What matters is that it reads the value being
  REPLACED (ordering), that it SUMS on re-entry rather than overwriting, and
  that it never blocks a transition.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Domain.SwapAttempt

  # A changeset over a record shaped like a mid-flight attempt. `seconds_ago` is
  # how long the record has been sitting in `phase`.
  defp changeset(phase, seconds_ago, timings \\ %{}) do
    Ash.Changeset.for_update(
      %SwapAttempt{
        phase: phase,
        last_phase_at: DateTime.shift(DateTime.utc_now(), second: -seconds_ago),
        phase_timings: timings
      },
      :advance_phase,
      %{},
      authorize?: false
    )
  end

  defp timings(changeset), do: Ash.Changeset.get_attribute(changeset, :phase_timings)

  describe "accrue_phase_time/1" do
    test "records time against the phase being LEFT, not the one being entered" do
      t = :swap_start_new |> changeset(30) |> SwapAttempt.accrue_phase_time() |> timings()

      assert Map.keys(t) == ["swap_start_new"]
      assert_in_delta t["swap_start_new"], 30.0, 1.0
    end

    test "SUMS on re-entry — a health-check retry re-fires every tick" do
      # The grace budget re-enters :swap_health_check_new on each tick; if this
      # overwrote, a phase that burned 10 minutes across 20 retries would report
      # only the last 30s and hide exactly the cost worth finding.
      t =
        :swap_health_check_new
        |> changeset(30, %{"swap_health_check_new" => 61.0})
        |> SwapAttempt.accrue_phase_time()
        |> timings()

      assert_in_delta t["swap_health_check_new"], 91.0, 1.0
    end

    test "keeps phases already recorded when accruing a new one" do
      t =
        :swap_wait_haproxy
        |> changeset(12, %{"swap_start_new" => 412.3})
        |> SwapAttempt.accrue_phase_time()
        |> timings()

      assert t["swap_start_new"] == 412.3
      assert_in_delta t["swap_wait_haproxy"], 12.0, 1.0
    end

    test "sub-second phases are kept, not floored to zero" do
      t = :swap_reap_old |> changeset(0) |> SwapAttempt.accrue_phase_time() |> timings()

      assert is_float(t["swap_reap_old"])
      assert t["swap_reap_old"] >= 0.0
    end

    test "a nil phase_timings (pre-migration row) is treated as empty" do
      t = :swap_start_new |> changeset(5, nil) |> SwapAttempt.accrue_phase_time() |> timings()

      assert_in_delta t["swap_start_new"], 5.0, 1.0
    end

    test "a record with no last_phase_at is left untouched rather than failing" do
      # Bookkeeping must never be the reason a swap cannot advance.
      cs =
        %SwapAttempt{phase: :swap_start_new, last_phase_at: nil, phase_timings: %{}}
        |> Ash.Changeset.for_update(:advance_phase, %{}, authorize?: false)
        |> SwapAttempt.accrue_phase_time()

      assert cs.valid?
      assert timings(cs) in [nil, %{}]
    end
  end

  describe "the transition actions wire it up" do
    test ":advance_phase accrues, then refreshes last_phase_at (order matters)" do
      before = DateTime.shift(DateTime.utc_now(), second: -45)

      cs =
        Ash.Changeset.for_update(
          %SwapAttempt{phase: :swap_start_new, last_phase_at: before, phase_timings: %{}},
          :advance_phase,
          %{phase: :swap_health_check_new},
          authorize?: false
        )

      # The 45s must land on the phase we left...
      assert_in_delta timings(cs)["swap_start_new"], 45.0, 1.0
      # ...and the clock must be reset for the phase we entered, or the next
      # accrual would double-count this interval.
      assert DateTime.after?(Ash.Changeset.get_attribute(cs, :last_phase_at), before)
    end

    test ":end_attempt accrues the FINAL phase, which would otherwise be lost" do
      cs =
        Ash.Changeset.for_update(
          %SwapAttempt{
            phase: :swap_drain,
            last_phase_at: DateTime.shift(DateTime.utc_now(), second: -18),
            phase_timings: %{"swap_start_new" => 100.0}
          },
          :end_attempt,
          %{outcome: :converged},
          authorize?: false
        )

      assert_in_delta timings(cs)["swap_drain"], 18.0, 1.0
      assert timings(cs)["swap_start_new"] == 100.0
    end

    test ":advance_phase on an ended attempt still refuses" do
      cs =
        Ash.Changeset.for_update(
          %SwapAttempt{
            phase: :swap_drain,
            last_phase_at: DateTime.utc_now(),
            ended_at: DateTime.utc_now(),
            phase_timings: %{}
          },
          :advance_phase,
          %{phase: :swap_reap_old},
          authorize?: false
        )

      refute cs.valid?
    end
  end
end
