defmodule OpsCenter.ControlPlane.Convergers.PatroniMemberTest do
  @moduledoc """
  B-768: the pure decision core of the Patroni DCS-absence Converger. It fires ONLY
  on the precise 2026-07-28 signature — `patroni.service` reports `active` on a
  fresh host fact, yet the LEADER'S view of the cluster does not list that host as
  a member. Every other combination must stay silent, because the converge action
  is a database restart.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Convergers.PatroniMember

  defp fact(name, opts \\ []) do
    %{
      server_name: name,
      collected_at: Keyword.get(opts, :collected_at, DateTime.utc_now()),
      services: %{"units" => %{"patroni.service" => Keyword.get(opts, :patroni, "active")}}
    }
  end

  defp member(name, role \\ "replica"), do: %{"member" => name, "role" => role, "leader" => role == "leader"}

  defp cluster(members, leader_view? \\ true), do: %{members: members, leader_view: leader_view?}

  describe "diagnose_from/2 — the 2026-07-28 signature" do
    test "a host whose unit is active but which is ABSENT from the leader's view diverges" do
      # Exactly the incident: patroni active on server4, leader sees only 3 + 5.
      view = cluster([member("server3"), member("server5", "leader")])
      facts = [fact("server4"), fact("server5")]

      assert [%{server: "server4", leader: "server5"}] = PatroniMember.diagnose_from(view, facts)
    end

    test "a host present in the member list is converged" do
      view = cluster([member("server4"), member("server5", "leader")])

      assert [] = PatroniMember.diagnose_from(view, [fact("server4"), fact("server5")])
    end

    test "the LEADER is never named — restarting it would trigger a failover" do
      view = cluster([member("server3"), member("server5", "leader")])

      # server5 IS the leader, so even though we hand it a host fact it must never
      # become a divergence (it is a member anyway; this pins the explicit guard).
      assert [] = PatroniMember.diagnose_from(view, [fact("server5")])

      # And when other hosts DO diverge, the leader is still not among them.
      divergences = PatroniMember.diagnose_from(view, [fact("server4"), fact("server5")])
      assert Enum.map(divergences, & &1.server) == ["server4"]
    end
  end

  describe "diagnose_from/2 — fail-safe guards" do
    test "a NON-leader view yields nothing (B-446: a partitioned member serves a stale local view)" do
      # This is the guard that stops the converger from manufacturing false
      # 'absent' verdicts during exactly the incident it watches for.
      view = cluster([member("server3"), member("server5", "leader")], false)

      assert [] = PatroniMember.diagnose_from(view, [fact("server4")])
    end

    test "a STALE host fact never acts" do
      view = cluster([member("server5", "leader")])
      stale = fact("server4", collected_at: DateTime.shift(DateTime.utc_now(), hour: -1))

      assert [] = PatroniMember.diagnose_from(view, [stale])
    end

    test "an INACTIVE patroni unit is not this class (ControlPlaneUnitFailed owns it)" do
      view = cluster([member("server5", "leader")])

      assert [] = PatroniMember.diagnose_from(view, [fact("server4", patroni: "failed")])
      assert [] = PatroniMember.diagnose_from(view, [fact("server4", patroni: "inactive")])
    end

    test "a host with no patroni unit at all is ignored" do
      view = cluster([member("server5", "leader")])
      no_patroni = %{server_name: "server6", collected_at: DateTime.utc_now(), services: %{}}

      assert [] = PatroniMember.diagnose_from(view, [no_patroni])
    end
  end

  describe "only_fusebox_hosts/2 (B-3047)" do
    test "a vm host (server3) is never a converge target: its fusebox RPC can only :nodedown" do
      divergences = [%{server: "server3"}, %{server: "server5"}]
      hosts = MapSet.new(["server4", "server5"])

      assert PatroniMember.only_fusebox_hosts(divergences, hosts) == [%{server: "server5"}]
    end

    test "an observation without the host set filters nothing" do
      assert PatroniMember.only_fusebox_hosts([%{server: "server3"}], nil) == [
               %{server: "server3"}
             ]
    end
  end

  describe "member_names/1 + leader_name/1" do
    test "extracts names and identifies the leader by role" do
      view = cluster([member("server3"), member("server4"), member("server5", "leader")])

      assert PatroniMember.member_names(view) == ~w(server3 server4 server5)
      assert PatroniMember.leader_name(view) == "server5"
    end

    test "no leader in the view → nil (and nothing is excluded as leader)" do
      assert PatroniMember.leader_name(cluster([member("server3")])) == nil
    end
  end

  describe "patroni_active_and_fresh?/1" do
    test "fresh + active" do
      assert PatroniMember.patroni_active_and_fresh?(fact("server4"))
    end

    test "fresh but not active" do
      refute PatroniMember.patroni_active_and_fresh?(fact("server4", patroni: "activating"))
    end

    test "active but stale" do
      refute PatroniMember.patroni_active_and_fresh?(
               fact("server4", collected_at: DateTime.shift(DateTime.utc_now(), second: -601))
             )
    end
  end
end
