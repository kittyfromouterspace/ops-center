defmodule OpsCenter.ControlPlane.Reconciler.Actuators.FuseboxConfigHealthGateTest do
  @moduledoc """
  B-899: `apply_config` used to end in an unconditional HTTP GET on
  `:4000/health`. An http-less placement (`health_check_strategy: :heartbeat`
  — example_app's ingest/build/parse/compute, build_agent) serves nothing there,
  so that gate could never pass: the apply failed every time, Fusebox rolled
  the env file back, `observed_config_hash` never advanced, and the reconciler
  re-dispatched forever. Four of example_app's six placements were in that
  livelock on 2026-08-04, each cycle restarting a live production VM and
  holding the single-threaded `Reconciler.Loop` for ~99s.

  B-278 #2 / B-141 taught the phased swap the same lesson and never reached
  apply_config. This is the predicate that carries it there.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: Actuator

  describe "health_gate/1" do
    test "an http-less placement gets no HTTP gate" do
      assert :none = Actuator.health_gate(%{health_check_strategy: :heartbeat})
    end

    test "accepts the string form, as every other strategy check in the tree does" do
      # `health_check_strategy` arrives as an atom from Ash and as a string from
      # the composition JSON that `Placements.effective_project/3` overlays.
      # Matching only the atom would silently leave composed placements on the
      # HTTP gate — which is the whole bug.
      assert :none = Actuator.health_gate(%{health_check_strategy: "heartbeat"})
    end

    test "an http placement keeps the HTTP gate" do
      assert :http = Actuator.health_gate(%{health_check_strategy: :http})
      assert :http = Actuator.health_gate(%{health_check_strategy: "http"})
    end

    test "defaults to the HTTP gate when the strategy is absent or unknown" do
      # Fail toward verifying rather than toward skipping: an unrecognised
      # strategy must not silently buy a placement a free pass.
      assert :http = Actuator.health_gate(%{health_check_strategy: nil})
      assert :http = Actuator.health_gate(%{})
    end
  end
end
