defmodule OpsCenter.ControlPlane.ReconcilerAppProbeGateTest do
  # async: false — toggles the global :recreate_app_probe_gate application env.
  use ExUnit.Case, async: false

  alias OpsCenter.ControlPlane.Reconciler
  alias OpsCenter.ControlPlane.Reconciler.Decision

  # B-982: the host-side attestation must be switchable off at RUNTIME. If the
  # probe is ever found to be lying — an app serving a static /health while
  # genuinely wedged, say — the operator has to be able to restore the old
  # behaviour on a host that is already misbehaving, without shipping a release
  # through the very control plane that is misbehaving. Same reasoning as
  # B-654's verdict flag and B-978's `:recreate_reporting_path_gate`.

  defp intent do
    %{
      desired_version: "art-v1",
      desired_config_hash: "cfg-v1",
      replica_servers: ["server1"],
      paused: false
    }
  end

  defp attested_but_app_dead_replica do
    %{
      observed_version: "art-v1",
      observed_config_hash: "cfg-v1",
      health: :ok,
      swap_phase: :idle,
      last_heartbeat_at: DateTime.utc_now(),
      app_last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -700),
      app_probe_status: "ok",
      app_probe_at: DateTime.utc_now()
    }
  end

  defp call do
    Reconciler.evaluate(%{
      server_name: "server1",
      intent: intent(),
      replica: attested_but_app_dead_replica(),
      artifact: %{status: :ready}
    })
  end

  describe "recreate_app_probe_gate" do
    test "defaults on: a fresh attestation holds the recreate" do
      assert %Decision{decision: :await_app_attested} = call()
    end

    test "flipped off: the identical replica recreates, exactly as before B-982" do
      Application.put_env(:ops_center, :recreate_app_probe_gate, false)
      on_exit(fn -> Application.delete_env(:ops_center, :recreate_app_probe_gate) end)

      assert %Decision{decision: :recreate_app_dead} = call()
    end

    test "the max-age bound is runtime-tunable too" do
      # Tightening it below zero must make even a just-now attestation stop
      # counting — the age check is a real bound, not decoration.
      Application.put_env(:ops_center, :app_probe_max_age_seconds, -1)
      on_exit(fn -> Application.delete_env(:ops_center, :app_probe_max_age_seconds) end)

      assert %Decision{decision: :recreate_app_dead} = call()
    end
  end
end
