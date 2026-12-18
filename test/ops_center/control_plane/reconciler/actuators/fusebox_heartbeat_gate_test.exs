defmodule OpsCenter.ControlPlane.Reconciler.Actuators.FuseboxHeartbeatGateTest do
  @moduledoc """
  B-126: the `:heartbeat` health-check strategy. For pull-mode VMs with no
  HTTP `/health` (build_agent), phase-2 `swap_health_check_new` gates on the
  in-VM heartbeat instead of an HTTP probe. This path is pure (no node RPC),
  so it unit-tests with plain ctx maps.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: Actuator
  alias OpsCenter.ControlPlane.Reconciler.Decision

  @target "fceb0de7aae4f34a2b9e24b1736934d1262c563b8b313b2db23a836fdd3f4c81"

  defp ctx(replica) do
    %{
      project: %{slug: "build_agent", health_check_strategy: :heartbeat, port: 4001},
      server: %{name: "server1"},
      decision: %Decision{decision: :swap_health_check_new, desired_version: @target},
      replica: replica
    }
  end

  defp replica(overrides) do
    Map.merge(
      %{observed_version: @target, health: :ok, last_heartbeat_at: DateTime.utc_now()},
      Map.new(overrides)
    )
  end

  test "passes when the new VM self-reports target + :ok + a fresh heartbeat" do
    assert :ok = Actuator.swap_health_check_new(ctx(replica([])))
  end

  test "awaits while observed_version has not yet flipped to the target (new VM still booting)" do
    assert {:error, :awaiting_heartbeat} =
             Actuator.swap_health_check_new(ctx(replica(observed_version: "old-version")))
  end

  test "fails the gate when health is not :ok — a real failure still rolls back after grace" do
    for bad <- [:down, :degraded, :unknown, :divergent] do
      assert {:error, :awaiting_heartbeat} =
               Actuator.swap_health_check_new(ctx(replica(health: bad)))
    end
  end

  test "fails the gate on a stale heartbeat even if health still reads :ok" do
    stale = DateTime.shift(DateTime.utc_now(), minute: -10)

    assert {:error, :awaiting_heartbeat} =
             Actuator.swap_health_check_new(ctx(replica(last_heartbeat_at: stale)))
  end

  test "a nil replica awaits rather than crashing" do
    assert {:error, :awaiting_heartbeat} = Actuator.swap_health_check_new(ctx(nil))
  end
end
