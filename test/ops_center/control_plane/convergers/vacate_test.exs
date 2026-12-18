defmodule OpsCenter.ControlPlane.Convergers.VacateTest do
  @moduledoc """
  B-639 inc3 — pure decision core of the host-vacate orchestration Converger.
  Exercises the rollup / readiness / redundancy-guard / interlock logic directly
  (no live RPC or DB), the same way the SwapLedger converger tests its core.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Convergers.Vacate

  # A replica map with just the fields the pure core reads.
  defp rep(attrs) do
    Map.merge(
      %{
        project_id: "p1",
        server_id: "s_drain",
        placement_name: "default",
        health: :ok,
        drain_safe: false,
        observed_version: "aae745b42c2b735"
      },
      Map.new(attrs)
    )
  end

  # The observe/0 shape for a single draining server (s_drain) with a peer (s_peer).
  defp observed(replicas, wanted_servers) do
    %{
      draining_ids: MapSet.new(["s_drain"]),
      replicas: replicas,
      server_names: %{"s_drain" => "server5", "s_peer" => "server4"},
      server_status: %{"s_drain" => :draining, "s_peer" => :online},
      wanted: %{"p1" => MapSet.new(wanted_servers)}
    }
  end

  describe "live?/1" do
    test "present-health replicas are live; :down is not" do
      for h <- [:ok, :degraded, :unknown, :divergent], do: assert(Vacate.live?(rep(health: h)))
      refute Vacate.live?(rep(health: :down))
      refute Vacate.live?(%{})
    end
  end

  describe "drained?/1" do
    test "only drain_safe == true counts as drained" do
      assert Vacate.drained?(rep(drain_safe: true))
      refute Vacate.drained?(rep(drain_safe: false))
      refute Vacate.drained?(rep(drain_safe: nil))
    end
  end

  describe "has_healthy_peer?/5 (placement-aware)" do
    setup do
      drain = MapSet.new(["s_drain"])
      %{drain: drain}
    end

    test "a same-placement :ok peer with a version on a non-draining other server counts", %{
      drain: drain
    } do
      replicas = [rep(server_id: "s_drain"), rep(server_id: "s_peer", health: :ok)]
      assert Vacate.has_healthy_peer?("p1", "default", "s_drain", replicas, drain)
    end

    test "a peer of a DIFFERENT placement does not count (2026-07-19: parse has no web peer)", %{
      drain: drain
    } do
      replicas = [rep(server_id: "s_peer", placement_name: "default", health: :ok)]
      refute Vacate.has_healthy_peer?("p1", "parse", "s_drain", replicas, drain)
    end

    test "a peer on ANOTHER draining server does not count", %{drain: _} do
      drain = MapSet.new(["s_drain", "s_peer"])
      replicas = [rep(server_id: "s_peer", health: :ok)]
      refute Vacate.has_healthy_peer?("p1", "default", "s_drain", replicas, drain)
    end

    test "a non-:ok peer does not count", %{drain: drain} do
      replicas = [rep(server_id: "s_peer", health: :degraded)]
      refute Vacate.has_healthy_peer?("p1", "default", "s_drain", replicas, drain)
    end

    test "a peer with no observed_version does not count", %{drain: drain} do
      replicas = [rep(server_id: "s_peer", health: :ok, observed_version: nil)]
      refute Vacate.has_healthy_peer?("p1", "default", "s_drain", replicas, drain)
    end

    test "the replica on the draining server itself is not its own peer", %{drain: drain} do
      replicas = [rep(server_id: "s_drain", health: :ok)]
      refute Vacate.has_healthy_peer?("p1", "default", "s_drain", replicas, drain)
    end

    test "a peer of a DIFFERENT project does not count", %{drain: drain} do
      replicas = [rep(server_id: "s_peer", project_id: "p2", health: :ok)]
      refute Vacate.has_healthy_peer?("p1", "default", "s_drain", replicas, drain)
    end
  end

  describe "participant?/1" do
    test "a boolean drain_safe (true or false) is a participant; nil / missing is not" do
      assert Vacate.participant?(rep(drain_safe: true))
      assert Vacate.participant?(rep(drain_safe: false))
      refute Vacate.participant?(rep(drain_safe: nil))
      refute Vacate.participant?(%{})
    end
  end

  describe "rollup/3" do
    setup do: %{drain: MapSet.new(["s_drain"])}

    test "all participants drained + same-placement peers → ready, everything reapable", %{
      drain: drain
    } do
      replicas = [
        rep(placement_name: "default", drain_safe: true),
        rep(placement_name: "ingest", drain_safe: true),
        # a same-placement healthy peer per placement on another server
        rep(server_id: "s_peer", placement_name: "default", health: :ok),
        rep(server_id: "s_peer", placement_name: "ingest", health: :ok)
      ]

      r = Vacate.rollup("s_drain", replicas, drain)
      assert r.ready?
      assert length(r.drained) == 2
      assert r.pending == []
      assert length(r.reapable) == 2
    end

    test "a nil-drain_safe replica (fusebox) is a non-participant — never blocks readiness", %{
      drain: drain
    } do
      replicas = [
        rep(placement_name: "parse", drain_safe: true),
        # fusebox: live, but never reports drain_safe → not a participant
        rep(placement_name: "default", project_id: "fusebox", drain_safe: nil)
      ]

      r = Vacate.rollup("s_drain", replicas, drain)
      assert r.ready?
      assert Enum.map(r.drained, & &1.placement_name) == ["parse"]
      assert Enum.map(r.non_participants, & &1.project_id) == ["fusebox"]
    end

    test "one not-yet-drained live replica blocks readiness", %{drain: drain} do
      replicas = [
        rep(placement_name: "default", drain_safe: true),
        rep(placement_name: "ingest", drain_safe: false),
        rep(server_id: "s_peer", health: :ok)
      ]

      r = Vacate.rollup("s_drain", replicas, drain)
      refute r.ready?
      assert Enum.map(r.pending, & &1.placement_name) == ["ingest"]
    end

    test "drained but no healthy peer → ready, but NOT reapable (redundancy guard)", %{
      drain: drain
    } do
      replicas = [rep(placement_name: "default", drain_safe: true)]
      r = Vacate.rollup("s_drain", replicas, drain)
      assert r.ready?
      assert length(r.drained) == 1
      assert r.reapable == []
    end

    test "an empty host is trivially vacate-ready", %{drain: drain} do
      r = Vacate.rollup("s_drain", [], drain)
      assert r.ready?
      assert r.drained == [] and r.pending == [] and r.reapable == []
    end

    test "a :down replica is ignored — it neither blocks readiness nor is reapable", %{
      drain: drain
    } do
      replicas = [
        rep(placement_name: "default", health: :down, drain_safe: false),
        rep(server_id: "s_peer", health: :ok)
      ]

      r = Vacate.rollup("s_drain", replicas, drain)
      assert r.ready?
      assert r.drained == [] and r.pending == [] and r.reapable == []
    end
  end

  describe "diagnose/1" do
    test "no draining servers → no divergences" do
      assert Vacate.diagnose(%{
               draining_ids: MapSet.new(),
               replicas: [rep(drain_safe: true)],
               server_names: %{},
               server_status: %{},
               wanted: %{}
             }) == []
    end

    test "vacate-ready + redundancy-safe + server already unplaced → a reap divergence (wanted?: false)" do
      replicas = [
        rep(placement_name: "default", drain_safe: true),
        rep(server_id: "s_peer", health: :ok)
      ]

      # p1's intent no longer wants s_drain (the B-629 interlock is OPEN).
      [d] = Vacate.diagnose(observed(replicas, ["s_peer"]))
      assert d.reason == :vacate_reap
      assert d.server_id == "s_drain"
      assert d.placement_name == "default"
      assert d.wanted? == false
    end

    test "vacate-ready but the placement is still wanted → divergence carries the interlock (wanted?: true)" do
      replicas = [
        rep(placement_name: "default", drain_safe: true),
        rep(server_id: "s_peer", health: :ok)
      ]

      # s_drain is still in replica_servers → converge/1 must refuse to reap.
      [d] = Vacate.diagnose(observed(replicas, ["s_drain", "s_peer"]))
      assert d.wanted? == true
    end

    test "a still-quiescing host yields no divergence (only progress logging)" do
      replicas = [
        rep(placement_name: "default", drain_safe: false),
        rep(server_id: "s_peer", health: :ok)
      ]

      assert Vacate.diagnose(observed(replicas, ["s_peer"])) == []
    end

    test "vacate-ready but no healthy peer → no reap divergence (last replica protected)" do
      replicas = [rep(placement_name: "default", drain_safe: true)]
      assert Vacate.diagnose(observed(replicas, ["s_peer"])) == []
    end
  end
end
