defmodule OpsCenter.ControlPlane.Convergers.SwapLedgerTest do
  @moduledoc """
  B-638: the pure orphan-detection core of the swap-ledger self-heal Converger. An
  open SwapAttempt is only abandoned when it is stale AND either (a) degenerate
  (`previous == target`, nothing to reap) or (b) superseded (stuck in `:swap_drain`
  while the replica already serves the target healthy) — never when a legitimately
  in-flight swap is progressing or the new VM isn't confirmed healthy on target.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Convergers.SwapLedger

  defp attempt(attrs) do
    Enum.into(attrs, %{
      phase: :swap_drain,
      previous_version: "old",
      target_version: "new"
    })
  end

  defp replica(attrs) do
    Enum.into(attrs, %{observed_version: "new", health: :ok})
  end

  describe "orphan_reason/2 — superseded (swap succeeded, ledger open)" do
    test "swap_drain + replica serving target healthy → :superseded" do
      assert SwapLedger.orphan_reason(attempt([]), replica([])) == :superseded
    end

    test "replica still on the OLD version → not an orphan (swap in progress)" do
      assert SwapLedger.orphan_reason(attempt([]), replica(observed_version: "old")) == nil
    end

    test "replica on target but NOT healthy → not an orphan (don't abandon mid-recovery)" do
      assert SwapLedger.orphan_reason(attempt([]), replica(health: :down)) == nil
    end

    test "nil replica → not superseded (only abandon when the new VM is visibly healthy)" do
      assert SwapLedger.orphan_reason(attempt([]), nil) == nil
    end

    test "a non-drain phase is never superseded, even if the replica is on target" do
      assert SwapLedger.orphan_reason(attempt(phase: :swap_start_new), replica([])) == nil
      assert SwapLedger.orphan_reason(attempt(phase: :swap_health_check_new), replica([])) == nil
    end
  end

  describe "orphan_reason/2 — degenerate (previous == target)" do
    test "previous == target → :degenerate regardless of replica" do
      a = attempt(previous_version: "v1", target_version: "v1")
      assert SwapLedger.orphan_reason(a, nil) == :degenerate
      assert SwapLedger.orphan_reason(a, replica(observed_version: "other")) == :degenerate
    end

    test "degenerate is detected in any phase (nothing to reap)" do
      a = attempt(phase: :swap_reap_old, previous_version: "v1", target_version: "v1")
      assert SwapLedger.orphan_reason(a, nil) == :degenerate
    end

    test "a normal attempt (previous != target) is not degenerate" do
      assert SwapLedger.orphan_reason(
               attempt(previous_version: "old", target_version: "new"),
               nil
             ) ==
               nil
    end
  end

  describe "outgoing_gone?/2 (B-637 inc2 liveness)" do
    test "gone when no running VM name carries the outgoing hash" do
      assert SwapLedger.outgoing_gone?("abcdef123456deadbeef", ["example-app-999999999999"])
      assert SwapLedger.outgoing_gone?("abcdef123456deadbeef", [])
    end

    test "NOT gone when a running VM name carries the outgoing hash12 (live drain)" do
      refute SwapLedger.outgoing_gone?("abcdef123456deadbeef", ["example-app-abcdef123456"])
    end

    test "a nil previous_version is never 'gone' (never abandon what we can't identify)" do
      refute SwapLedger.outgoing_gone?(nil, [])
    end
  end

  describe "apply_liveness/4 (B-637 inc2 safety gate)" do
    defp cand(reason, attrs \\ []) do
      Enum.into(attrs, %{
        reason: reason,
        server_id: "srv4",
        previous_version: "abcdef123456deadbeef",
        attempt_id: "a"
      })
    end

    @servers %{"srv4" => "server4", "srv6" => "server6"}

    test "degenerate always passes (no distinct outgoing VM)" do
      c = cand(:degenerate)
      assert apply = SwapLedger.apply_liveness([c], @servers, MapSet.new(), %{})
      assert apply == [c]
    end

    test "superseded passes only when server observed AND outgoing confirmed gone" do
      c = cand(:superseded, server_id: "srv4")
      covered = MapSet.new(["server4"])
      # outgoing hash NOT among server4's running names → gone → abandon
      assert SwapLedger.apply_liveness([c], @servers, covered, %{
               "server4" => ["example-app-000000000000"]
             }) == [c]
    end

    test "superseded is DROPPED when the outgoing VM is still running (live drain)" do
      c = cand(:superseded, server_id: "srv4")
      covered = MapSet.new(["server4"])
      running = %{"server4" => ["example-app-abcdef123456"]}
      assert SwapLedger.apply_liveness([c], @servers, covered, running) == []
    end

    test "superseded is DROPPED when the server was not observed (fail-safe)" do
      c = cand(:superseded, server_id: "srv6")
      # server6 not in covered (scan failed / disconnected) → don't abandon
      assert SwapLedger.apply_liveness([c], @servers, MapSet.new(["server4"]), %{}) == []
    end
  end

  describe "stale?/3" do
    test "at/after the threshold is stale" do
      now = ~U[2026-07-16 08:00:00Z]
      assert SwapLedger.stale?(~U[2026-07-16 07:58:00Z], now, 120)
      assert SwapLedger.stale?(~U[2026-07-16 07:57:00Z], now, 120)
    end

    test "within the threshold is NOT stale (a fresh swap is never touched)" do
      now = ~U[2026-07-16 08:00:00Z]
      refute SwapLedger.stale?(~U[2026-07-16 07:59:30Z], now, 120)
    end

    test "a nil last_phase_at is never stale" do
      refute SwapLedger.stale?(nil, ~U[2026-07-16 08:00:00Z], 120)
    end
  end
end
