defmodule OpsCenter.ControlPlane.Convergers.ManagedUnitTest do
  @moduledoc """
  B-827 — the action half of `ManagedServiceDown` / `ControlPlaneUnitFailed`.

  The interesting cases are the ones that must NOT produce a restart: a stale
  fact, an absent unit (not part of this host class), a parked declaration, and
  the two units this converger deliberately does not own.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Convergers.ManagedUnit

  defp fact(server, units, opts \\ []) do
    %{
      server_name: server,
      collected_at: Keyword.get(opts, :collected_at, DateTime.utc_now()),
      services: %{"units" => units}
    }
  end

  defp svc(name, opts \\ []) do
    %{
      name: name,
      kind: Keyword.get(opts, :kind, :host_unit),
      enabled: Keyword.get(opts, :enabled, true),
      hosts: Keyword.get(opts, :hosts, []),
      criticality: Keyword.get(opts, :criticality, :high),
      recovery: Keyword.get(opts, :recovery, nil)
    }
  end

  # What every Firecracker host reports for its own allow-list after B-850.
  @allowed %{
    "server4" => ~w(haproxy patroni pgbouncer victorialogs fusebox meilisearch pg-replica-proxy),
    "server5" => ~w(haproxy patroni pgbouncer victorialogs fusebox meilisearch pg-replica-proxy),
    "server6" => ~w(haproxy patroni pgbouncer victorialogs fusebox meilisearch pg-replica-proxy),
    "server7" => ~w(haproxy patroni pgbouncer victorialogs fusebox meilisearch pg-replica-proxy)
  }

  defp diagnose(facts, services), do: ManagedUnit.diagnose_from(facts, services, @allowed)

  describe "diagnoses a declared unit that is not active" do
    test "a failed haproxy on a host it is declared for" do
      facts = [fact("server6", %{"haproxy.service" => "failed"})]
      services = [svc("haproxy.service", hosts: ["server6"])]

      assert [d] = diagnose(facts, services)
      assert d.unit == "haproxy.service"
      assert d.server == "server6"
      assert d.state == "failed"
      assert d.convergeable
    end

    test "`inactive` counts too — a stopped unit is as much an outage as a failed one" do
      # B-698's whole lesson: server6's haproxy read `failed`, but a unit that was
      # stopped or masked reads `inactive` and cuts the host off just the same.
      facts = [fact("server5", %{"pgbouncer.service" => "inactive"})]

      assert [%{state: "inactive"}] =
               diagnose(facts, [svc("pgbouncer.service")])
    end

    test "an empty hosts list means anywhere" do
      facts = [fact("server7", %{"victorialogs.service" => "failed"})]

      assert [_] = diagnose(facts, [svc("victorialogs.service")])
    end
  end

  describe "does NOT diagnose" do
    test "an active unit" do
      facts = [fact("server4", %{"haproxy.service" => "active"})]

      assert diagnose(facts, [svc("haproxy.service")]) == []
    end

    test "a unit the host does not report at all" do
      # Fusebox omits units whose LoadState is `not-found`. Absence means "not
      # part of this host class" — treating it as down would accuse a build host
      # of lacking a compute-only unit on every single tick.
      facts = [fact("server6", %{"fusebox.service" => "active"})]

      assert diagnose(facts, [svc("pgbouncer.service")]) == []
    end

    test "a STALE fact" do
      # The pump is ~60s. Acting on a minutes-old view risks restarting a unit
      # that has already recovered.
      old = DateTime.shift(DateTime.utc_now(), minute: -20)
      facts = [fact("server4", %{"haproxy.service" => "failed"}, collected_at: old)]

      assert diagnose(facts, [svc("haproxy.service")]) == []
    end

    test "a PARKED declaration" do
      facts = [fact("server4", %{"haproxy.service" => "failed"})]

      assert diagnose(facts, [svc("haproxy.service", enabled: false)]) == []
    end

    test "a unit declared for OTHER hosts" do
      facts = [fact("server6", %{"haproxy.service" => "failed"})]
      services = [svc("haproxy.service", hosts: ["server4", "server5"])]

      assert diagnose(facts, services) == []
    end

    test "a non-:host_unit row" do
      facts = [fact("server4", %{"chat-vm" => "failed"})]

      assert diagnose(facts, [svc("chat-vm", kind: :pinned_vm)]) == []
    end
  end

  describe "the two units this converger deliberately does not own" do
    test "patroni — Convergers.PatroniMember owns it, under a much narrower condition" do
      # Two convergers restarting patroni for different reasons is the race
      # manifest §4 invariant 1 forbids. Its registry row also says outright: do
      # not blind-restart, a restart on the leader triggers a failover.
      facts = [fact("server4", %{"patroni.service" => "failed"})]

      assert diagnose(facts, [svc("patroni.service")]) == []
      refute ManagedUnit.declared_host_unit?(svc("patroni.service"))
    end

    test "fusebox — the converge primitive is an RPC INTO fusebox" do
      facts = [fact("server4", %{"fusebox.service" => "failed"})]

      assert diagnose(facts, [svc("fusebox.service")]) == []
    end
  end

  describe "units fusebox will not restart are surfaced, not dropped" do
    test "falco is diagnosed but marked unconvergeable" do
      # Deliberately excluded from the fence (B-850): the security daemon that
      # watches the control plane must not be restartable by it. A bound that
      # hides what it excluded reads as coverage it does not have.
      facts = [fact("server6", %{"falco-modern-bpf.service" => "failed"})]

      assert [d] = diagnose(facts, [svc("falco-modern-bpf.service")])
      refute d.convergeable
    end

    test "meilisearch IS convergeable — the mirror used to say otherwise" do
      # The defect B-850 removed: the ops_center copy of the allow-list was
      # transcribed from a truncated read and omitted meilisearch, so this
      # converger would have declined to restart a unit fusebox was perfectly
      # willing to restart.
      facts = [fact("server6", %{"meilisearch.service" => "failed"})]

      assert [d] = diagnose(facts, [svc("meilisearch.service")])
      assert d.convergeable
    end

    test "a host whose allow-list could NOT be read converges nothing" do
      # "I do not know whether I am allowed" must never read as "I am allowed".
      facts = [fact("server6", %{"haproxy.service" => "failed"})]

      assert [d] = ManagedUnit.diagnose_from(facts, [svc("haproxy.service")], %{})
      refute d.convergeable
    end

    test "converge refuses rather than making a doomed RPC" do
      assert {:error, {:not_restartable_by_fusebox, "meilisearch.service", "server6"}} =
               ManagedUnit.converge(%{
                 convergeable: false,
                 unit: "meilisearch.service",
                 server: "server6"
               })
    end

    test "restartable? answers from THIS HOST's list, not a copy" do
      allowed = @allowed["server4"]

      assert ManagedUnit.restartable?("haproxy.service", allowed)
      assert ManagedUnit.restartable?("meilisearch.service", allowed)
      assert ManagedUnit.restartable?("pg-replica-proxy.service", allowed)

      refute ManagedUnit.restartable?("falco-modern-bpf.service", allowed)
      refute ManagedUnit.restartable?("legacy-tunnel.service", allowed)

      # nil = could not ask. Fails toward declining.
      refute ManagedUnit.restartable?("haproxy.service", nil)
    end

    test "base_name strips the suffix fusebox's allow-list does not use" do
      assert ManagedUnit.base_name("haproxy.service") == "haproxy"
      assert ManagedUnit.base_name("haproxy") == "haproxy"
    end
  end

  describe "one divergence per (unit, host)" do
    test "the same unit down on two hosts is two divergences with distinct keys" do
      facts = [
        fact("server4", %{"haproxy.service" => "failed"}),
        fact("server5", %{"haproxy.service" => "failed"})
      ]

      assert [a, b] = diagnose(facts, [svc("haproxy.service")])
      assert ManagedUnit.divergence_key(a) != ManagedUnit.divergence_key(b)
    end
  end

  describe "shipping posture" do
    test "defaults to shadow — it must never act on first deploy" do
      assert ManagedUnit.mode() == :shadow
    end

    test "rate limit is far longer than any systemd start-limit window" do
      # server6's haproxy burned a 5-restart budget in under a second. One restart
      # per 10 minutes cannot resemble that.
      assert ManagedUnit.rate_limit_ms() >= to_timeout(minute: 10)
    end
  end

  describe "B-959: which hosts this tick will RPC" do
    # server3 is a `db_voters` host. The mesh/base/falco/victorialogs plays
    # iterate it, so it legitimately reports managed units — and it has never run
    # fusebox. Keying the allow-list fetch off "reported facts" therefore dialled
    # a node correctly absent from the cluster, twice a tick from both ops_center
    # nodes, which an operator read as leadership flapping.
    @fusebox_hosts MapSet.new(~w(server4 server5 server6 server7))

    test "a host that reports facts but runs no fusebox is never dialled" do
      facts = [
        fact("server4", %{"haproxy.service" => "active"}),
        fact("server3", %{"victorialogs.service" => "active"})
      ]

      targets = ManagedUnit.rpc_targets(facts, @fusebox_hosts)

      assert "server4" in targets
      refute "server3" in targets, "server3 is a Patroni voter with no fusebox"
    end

    test "every fusebox host that reported is dialled exactly once" do
      facts = [
        fact("server6", %{"haproxy.service" => "active"}),
        fact("server6", %{"patroni.service" => "active"}),
        fact("server7", %{"haproxy.service" => "active"})
      ]

      targets = ManagedUnit.rpc_targets(facts, @fusebox_hosts)

      assert Enum.sort(targets) == ~w(server6 server7)
    end

    test "an empty capability set dials nobody rather than everybody" do
      # The fallback direction matters: not knowing which hosts run fusebox must
      # not mean "try them all", which is the guess this ticket removes.
      facts = [fact("server4", %{"haproxy.service" => "active"})]

      assert ManagedUnit.rpc_targets(facts, MapSet.new()) == []
    end
  end
end
