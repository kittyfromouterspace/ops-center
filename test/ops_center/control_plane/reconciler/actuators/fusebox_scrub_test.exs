defmodule OpsCenter.ControlPlane.Reconciler.Actuators.FuseboxScrubTest do
  @moduledoc """
  A remote crash reason carries call ARGUMENTS in its stacktrace; our RPC
  arguments include boot tokens and the resolved secret bundle. On
  2026-11-24/25 an inspected function_clause reason put the fleet SSH CA key
  into VictoriaLogs. rpc_call must strip arguments, keeping M/F/arity.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox

  @secret "-----BEGIN OPENSSH PRIVATE KEY----- not-a-real-key"

  test "a function_clause EXIT keeps module, function, arity and location but no arguments" do
    reason =
      {:EXIT,
       {:function_clause,
        [
          {Fusebox.ControlPlane, :push_boot_token,
           [
             "ops_center",
             "abc",
             %{token: "t", bundle: %{"FLEET_SSH_USER_CA" => @secret}},
             [placement_name: "default"]
           ], [file: ~c"lib/fusebox/control_plane.ex", line: 1121]},
          {:rpc, :local_call, 3, [file: ~c"rpc.erl", line: 1]}
        ]}}

    scrubbed = Fusebox.scrub_crash_args(reason)

    refute inspect(scrubbed, limit: :infinity, printable_limit: :infinity) =~ "PRIVATE KEY"
    refute inspect(scrubbed, limit: :infinity, printable_limit: :infinity) =~ "\"t\""

    assert {:EXIT, {:function_clause, [{Fusebox.ControlPlane, :push_boot_token, 4, loc} | _]}} =
             scrubbed

    assert loc[:line] == 1121
  end

  test "frames that already carry an arity are left alone" do
    frame = {:rpc, :local_call, 3, [file: ~c"rpc.erl", line: 1]}
    assert Fusebox.scrub_crash_args({:EXIT, {:badarg, [frame]}}) == {:EXIT, {:badarg, [frame]}}
  end

  test "non-crash reasons pass through unchanged" do
    assert Fusebox.scrub_crash_args(:nodedown) == :nodedown
    assert Fusebox.scrub_crash_args({:timeout, 5}) == {:timeout, 5}
  end
end
