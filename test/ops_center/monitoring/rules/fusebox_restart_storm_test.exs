defmodule OpsCenter.Monitoring.Rules.FuseboxRestartStormTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.FuseboxRestartStorm

  # `finding/2` is pure — feed it a server name and the windowed restart count
  # without touching a live cluster.

  describe "finding/2 — fire threshold" do
    test "does not fire on a normal single self-deploy restart" do
      assert [] = FuseboxRestartStorm.finding("server1", {:ok, 1})
    end

    test "does not fire at exactly the threshold (deploy + a config reload)" do
      assert [] = FuseboxRestartStorm.finding("server1", {:ok, 2})
    end

    test "fires above the threshold" do
      assert [%Finding{} = f] = FuseboxRestartStorm.finding("server1", {:ok, 3})
      assert f.scope_key == "server1"
      assert f.severity == :warning
      assert f.message =~ "restart storm"
      assert f.metadata["restart_count"] == 3
      assert f.metadata["server"] == "server1"
    end

    test "does not fire on zero restarts" do
      assert [] = FuseboxRestartStorm.finding("server1", {:ok, 0})
    end
  end

  describe "finding/2 — severity escalation" do
    test "escalates to :critical at the storm rate" do
      assert [%Finding{severity: :critical}] = FuseboxRestartStorm.finding("server1", {:ok, 5})
    end

    test "the 2026-06-06 incident rate (~13/10m) is critical" do
      assert [%Finding{severity: :critical} = f] =
               FuseboxRestartStorm.finding("server2", {:ok, 13})

      assert f.metadata["restart_count"] == 13
    end

    test "just below the page threshold stays :warning" do
      assert [%Finding{severity: :warning}] = FuseboxRestartStorm.finding("server1", {:ok, 4})
    end
  end

  describe "finding/2 — :unknown stays quiet" do
    test "emits nothing when the host status is unknown (RPC unreachable)" do
      # FuseboxPeerUnreachable owns the unreachable case; we must not
      # double-page during the very restart window this rule names.
      assert [] = FuseboxRestartStorm.finding("server1", :unknown)
    end
  end

  describe "rule wiring" do
    test "ships in shadow and routes :notify" do
      assert FuseboxRestartStorm.route() == :notify
      assert %DateTime{} = FuseboxRestartStorm.shadow_until()
    end

    test "derived alert_type is allowed by the Alert enum (B-073 coverage)" do
      type =
        FuseboxRestartStorm
        |> Module.split()
        |> List.last()
        |> Macro.underscore()
        |> String.to_atom()

      allowed =
        OpsCenter.Domain.Alert
        |> Ash.Resource.Info.attribute(:alert_type)
        |> Map.fetch!(:constraints)
        |> Keyword.fetch!(:one_of)

      assert type == :fusebox_restart_storm
      assert type in allowed
    end
  end
end
