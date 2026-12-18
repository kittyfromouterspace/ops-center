defmodule OpsCenter.Monitoring.Rules.ManagedServiceDownTest do
  @moduledoc """
  B-823 — one generic rule for every declared non-Project thing.

  The decision matrix is asserted here rather than against a live fleet, because
  the two states that matter most are the ones that are hard to produce on
  demand: a stale host-facts row, and kernel truth being unreadable. Both must
  report UNKNOWN, never "down" — a rule that manufactures an outage from its own
  blindness is worse than no rule.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.ManagedServiceDown

  @now ~U[2026-07-30 12:00:00Z]
  @fresh ~U[2026-07-30 11:59:00Z]
  @stale ~U[2026-07-30 11:00:00Z]

  defp service(attrs) do
    Map.merge(
      %{
        name: "meilisearch.service",
        kind: :host_unit,
        hosts: ["server4"],
        criticality: :normal,
        recovery: "ansible meilisearch role",
        owner: nil,
        enabled: true
      },
      attrs
    )
  end

  defp fact(host, units, collected_at \\ @fresh) do
    %{server_name: host, collected_at: collected_at, services: %{"units" => units}}
  end

  defp vm_index(map), do: Map.new(map, fn {k, v} -> {k, MapSet.new(v)} end)

  # B-1063: fusebox now also reports the watch-list it actually used.
  defp fact_watching(host, units, watched, collected_at \\ @fresh) do
    %{
      server_name: host,
      collected_at: collected_at,
      services: %{"units" => units, "watched_units" => watched}
    }
  end

  describe ":host_unit" do
    test "an active unit produces nothing" do
      facts = [fact("server4", %{"meilisearch.service" => "active"})]
      assert ManagedServiceDown.findings_for(service(%{}), facts, %{}, @now) == []
    end

    test "an inactive unit is down — stopped is as much an outage as failed" do
      # B-698: systemd only reports `failed` for a crash; a unit that was stopped
      # or masked reads `inactive`, and server6's haproxy sat exactly like that
      # for a week.
      facts = [fact("server4", %{"meilisearch.service" => "inactive"})]

      [f] = ManagedServiceDown.findings_for(service(%{}), facts, %{}, @now)
      assert f.scope_key == "meilisearch.service/server4"
      assert f.message =~ "inactive"
    end

    test "a unit the host does not report at all is down" do
      facts = [fact("server4", %{"haproxy.service" => "active"})]

      [f] = ManagedServiceDown.findings_for(service(%{}), facts, %{}, @now)
      assert f.message =~ "not present"
    end

    test "STALE facts are unknown, not down" do
      # The host stopped reporting. That is a reporting problem, not evidence the
      # unit died — judging on a frozen row is the B-147 lesson.
      facts = [fact("server4", %{"meilisearch.service" => "active"}, @stale)]
      assert ManagedServiceDown.findings_for(service(%{}), facts, %{}, @now) == []
    end

    test "no facts for the host at all is unknown, not down" do
      assert ManagedServiceDown.findings_for(service(%{}), [], %{}, @now) == []
    end
  end

  describe ":pinned_vm" do
    setup do
      %{svc: service(%{name: "chat-vm", kind: :pinned_vm, hosts: ["server4", "server5"]})}
    end

    test "present in kernel truth on both hosts produces nothing", %{svc: svc} do
      index = vm_index(%{"server4" => ["chat-vm"], "server5" => ["chat-vm"]})
      assert ManagedServiceDown.findings_for(svc, [], index, @now) == []
    end

    test "missing on ONE host reports only that host", %{svc: svc} do
      # The B-726 shape: server5's VM destroyed while server4 kept serving. Losing
      # one node must be visible before losing both.
      index = vm_index(%{"server4" => ["chat-vm"], "server5" => ["blog-abc"]})

      [f] = ManagedServiceDown.findings_for(svc, [], index, @now)
      assert f.scope_key == "chat-vm/server5"
      assert f.message =~ "kernel truth"
    end

    test "missing on both hosts reports both", %{svc: svc} do
      # B-818: down on both nodes for ~25h with every indicator green.
      index = vm_index(%{"server4" => [], "server5" => []})

      keys = svc |> ManagedServiceDown.findings_for([], index, @now) |> Enum.map(& &1.scope_key)
      assert Enum.sort(keys) == ["chat-vm/server4", "chat-vm/server5"]
    end

    test "kernel truth UNAVAILABLE fails open — never a fleet-wide false outage", %{svc: svc} do
      # RunningVms RPCs every fusebox node. One blip must not report every pinned
      # VM in the fleet as down.
      assert ManagedServiceDown.findings_for(svc, [], :unavailable, @now) == []
    end
  end

  describe "criticality and un-evaluated kinds" do
    test "criticality drives severity" do
      facts = [fact("server4", %{"meilisearch.service" => "inactive"})]

      for {crit, sev} <- [{:high, :critical}, {:normal, :warning}, {:low, :info}] do
        [f] = ManagedServiceDown.findings_for(service(%{criticality: crit}), facts, %{}, @now)
        assert f.severity == sev
      end
    end

    test "kinds without observation yet are skipped, NOT reported healthy or down" do
      # A rule that silently reports "live" for a kind it cannot see would be
      # worse than one that says nothing. These land with B-828 / Tier 2.
      for kind <- [:timer, :data_service, :external] do
        svc = service(%{kind: kind, name: "db-backup"})

        assert ManagedServiceDown.findings_for(svc, [], %{}, @now) == [],
               "#{kind} must not produce findings until its observation exists"
      end
    end

    test "the finding carries the recovery note, which is the point of D1" do
      facts = [fact("server4", %{"meilisearch.service" => "inactive"})]
      [f] = ManagedServiceDown.findings_for(service(%{}), facts, %{}, @now)

      assert f.metadata["recovery"] == "ansible meilisearch role"
      assert f.metadata["kind"] == "host_unit"
    end
  end

  describe "rule contract" do
    test "ships in shadow and its runbook exists" do
      assert ManagedServiceDown.route() == :notify
      assert %DateTime{} = ManagedServiceDown.shadow_until()

      path = Path.join("infrastructure/runbooks", ManagedServiceDown.runbook_path())
      assert File.exists?(path), "missing runbook at #{path} — boot enforces this"
    end
  end

  describe "B-1063: a unit the host was never asked to watch" do
    # The 2026-09-03 noise. Fusebox fetches its watch-list from ops_center once
    # per pump cycle and, on ANY failure, silently falls back to a built-in set
    # of six units. Every declared unit outside that set then vanishes from
    # `units` — on the live fleet, exactly meilisearch.service and
    # falco-modern-bpf.service. Read as "down", one flaky GET became a
    # fleet-wide false outage, flapping every minute across three hosts and
    # burying a genuinely wedged server4 under 124 Discord messages an hour.

    test "is UNKNOWN, not down, when the host says what it watched" do
      facts = [
        fact_watching(
          "server4",
          %{"haproxy.service" => "active"},
          ["haproxy.service", "pgbouncer.service"]
        )
      ]

      assert ManagedServiceDown.findings_for(service(%{}), facts, %{}, @now) == []
    end

    test "is still DOWN when the host watched it and did not report it active" do
      # The fallback must not become a way to hide a real outage: if the unit IS
      # in the watch-list, its absence still means down.
      facts = [
        fact_watching(
          "server4",
          %{"haproxy.service" => "active"},
          ["haproxy.service", "meilisearch.service"]
        )
      ]

      [f] = ManagedServiceDown.findings_for(service(%{}), facts, %{}, @now)
      assert f.message =~ "unit not present"
    end

    test "an inactive watched unit is down as before" do
      facts = [
        fact_watching(
          "server4",
          %{"meilisearch.service" => "inactive"},
          ["meilisearch.service"]
        )
      ]

      [f] = ManagedServiceDown.findings_for(service(%{}), facts, %{}, @now)
      assert f.message =~ "inactive"
    end

    test "a fusebox too old to report a watch-list keeps the previous behaviour" do
      # Backwards compatibility is load-bearing during the rollout: if a missing
      # key meant "not watched", every host would go :unknown the moment this
      # ships and the rule would be blind fleet-wide until fusebox caught up.
      facts = [fact("server4", %{"haproxy.service" => "active"})]

      [f] = ManagedServiceDown.findings_for(service(%{}), facts, %{}, @now)
      assert f.message =~ "unit not present"
    end
  end

  describe "planned Meili downtime (gated out of the search pool)" do
    defp meili_down_findings(host) do
      facts = [fact(host, %{"meilisearch.service" => "inactive"})]

      ManagedServiceDown.findings_for(
        service(%{hosts: [host], criticality: :high}),
        facts,
        %{},
        @now
      )
    end

    test "a gated-out host's stopped Meili is an info 'rolling' finding, same alert row" do
      [orig] = meili_down_findings("server5")
      assert orig.severity == :critical

      assert [f] = ManagedServiceDown.soften_gated_meili([orig], MapSet.new(["server5"]))
      assert f.severity == :info
      assert f.scope_key == orig.scope_key
      assert f.message =~ "out of rotation on purpose"
      assert f.metadata["planned"] == true
    end

    test "Meili down on a host that is NOT gated stays critical" do
      [orig] = meili_down_findings("server4")
      assert ManagedServiceDown.soften_gated_meili([orig], MapSet.new(["server5"])) == [orig]
    end

    test "other services on a gated host are untouched" do
      facts = [fact("server5", %{"haproxy.service" => "failed"})]

      [f] =
        ManagedServiceDown.findings_for(
          service(%{name: "haproxy.service", hosts: ["server5"], criticality: :high}),
          facts,
          %{},
          @now
        )

      assert ManagedServiceDown.soften_gated_meili([f], MapSet.new(["server5"])) == [f]
    end
  end
end
