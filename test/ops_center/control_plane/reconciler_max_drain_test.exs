defmodule OpsCenter.ControlPlane.ReconcilerMaxDrainTest do
  @moduledoc """
  B-637: the force-reap drain bound is now a config tunable (was a hardcoded 9000s
  / 2h) with a saner default, so a `:drain_when_idle` swap awaiting `drain_safe`
  terminates in minutes and is adjustable during incident triage.
  """
  # async: false — toggles the global :max_drain_seconds application env.
  use ExUnit.Case, async: false

  alias OpsCenter.ControlPlane.Reconciler

  setup do
    on_exit(fn -> Application.delete_env(:ops_center, :max_drain_seconds) end)
    :ok
  end

  test "defaults to 3600s (1h) — no longer the 2h that let orphans linger and page" do
    Application.delete_env(:ops_center, :max_drain_seconds)
    assert Reconciler.max_drain_seconds() == 3_600
    assert Reconciler.max_drain_seconds() < 9_000
  end

  test "honours the global config override (raise for long drains / lower for triage)" do
    Application.put_env(:ops_center, :max_drain_seconds, 300)
    assert Reconciler.max_drain_seconds() == 300

    Application.put_env(:ops_center, :max_drain_seconds, 9_000)
    assert Reconciler.max_drain_seconds() == 9_000
  end
end
