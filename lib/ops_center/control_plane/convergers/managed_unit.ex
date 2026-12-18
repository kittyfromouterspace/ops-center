defmodule OpsCenter.ControlPlane.Convergers.ManagedUnit do
  @moduledoc """
  B-827 (Tier 3 of the B-820 registry): a Converger for ONE divergence class — a
  declared `:host_unit` `ManagedService` that is **not active** on a host it is
  declared for.

  ## Why

  `ManagedServiceDown` (B-823) and `ControlPlaneUnitFailed` (B-698) detect this.
  Neither can fix it, and manifest §2.12 is explicit that a condition a rule can
  DETECT but only a human can FIX is a *reconciliation gap*, not a monitoring
  feature. a build host's haproxy sat `failed` for a week, cutting every VM on the
  host off the control-plane `:443` hairpin. Recovery was one `systemctl restart`
  that nobody was there to run.

  ## The loop (§3.8)

  * OBSERVE — the pumped `HostFact.services.units` (systemd's own `ActiveState`,
    not a cache) plus the `ManagedService` declarations.
  * DIAGNOSE — a declared, enabled `:host_unit` whose FRESH fact reports a state
    other than `active` on a host it is declared for.
  * CONVERGE — `Fusebox.Systemd.action(:restart, unit)` over Fusebox RPC.
  * VERIFY — ask fusebox `is_active` **directly**, not the next pumped fact. The
    pump is ~60 s, so a fact-based verify would read the pre-restart state and
    report a working converge as failed. Lowest truth AND immediate.

  ## Two units this deliberately does NOT touch

  Both are single-writer questions (§4 invariant 1), not oversights:

  * **`patroni.service`** — `Convergers.PatroniMember` (B-768) already converges
    patroni under a much narrower and safer condition (unit active but absent
    from the raft DCS). Its own registry row says *"Do NOT blind-restart… a
    restart on the leader triggers a failover."* Two convergers restarting
    patroni for different reasons is exactly the race §4 forbids.
  * **`fusebox.service`** — structurally unreachable: the converge primitive is
    an RPC *into* fusebox, so a dead fusebox cannot be restarted this way, and a
    live one restarting itself on a control-plane instruction is the self-restart
    storm B-097/B-235 already cost us.

  ## Bounded attempts

  The ticket's sharpest constraint: a build host's haproxy burned its 5-restart
  systemd budget in **under a second** and then stayed `failed` for a week. Two
  independent bounds here:

  * `rate_limit_ms/0` — at most one restart per unit per 10 minutes, so this can
    never resemble a systemd start-limit burn;
  * `@max_attempts` consecutive attempts per divergence, after which the
    converger STOPS and leaves it to the alert. A unit that has not recovered
    after three spaced restarts will not recover from a fourth; continuing would
    only convert a visible outage into a visible outage plus a restart loop.

  The counter resets when the divergence clears, so a unit that recovers gets its
  full budget back for the next, unrelated failure.

  ## Units fusebox will not restart

  `Fusebox.Systemd` validates every action against an allow-list — the
  blast-radius fence that stops a compromised or merely buggy control plane from
  driving arbitrary systemd on every host. Not every declared `:host_unit` is on
  it: `falco-modern-bpf` is deliberately excluded (the security daemon that
  watches the control plane should not be restartable by it) and so are the
  credential-bearing scraper tunnels.

  Those units are still DIAGNOSED, and their divergence carries
  `convergeable: false` so `/drift` shows them as "down, and this converger may
  not act". They are not silently dropped: a bound that hides what it excluded
  reads as coverage it does not have.

  **The list is ASKED FOR, per host, never mirrored** (B-850). The first cut of
  this module kept a copy in ops_center source, and the copy was wrong within a
  day — transcribed from a truncated read, it omitted `meilisearch`, so this
  converger would have declined to restart a unit fusebox was perfectly willing
  to restart. Two copies of a security boundary is a defect even while they
  agree, because nothing makes them agree.

  A host whose allow-list cannot be read contributes `convergeable: false` for
  every unit: "I could not ask" must fail toward declining, never toward acting.

  ## Safety

  * Gated by `:managed_unit_converger_mode`, default `:shadow` (§1.6 + the B-247
    detect-before-act discipline).
  * `enabled: false` on a row is a per-service off-switch — a parked declaration
    is never converged.
  * A stale fact (older than #{600} s) never acts. The pump is ~60 s; acting on a
    minutes-old view risks restarting a unit that already recovered.
  * A unit ABSENT from the reported map is not divergent. Fusebox omits units
    whose `LoadState` is `not-found`, so absence means "this host class does not
    have it", and treating that as down would accuse a build host of lacking a
    compute-only unit.
  * **A unit in a TRANSITIONAL state is not divergent (B-1043).** `activating`,
    `deactivating` and `reloading` mean "its owner is working on it", not "down".
  * **A divergence is converged only once it has SURVIVED `confirm_after_ms/0`
    (B-1043)** — never on the tick that discovers it. The mechanism is the
    Runner's (B-1044); this module only declares the window.
  * **Only the leader converges (B-1043).** Enforced upstream by the Runner's
    `singleton?/0` default; see `OpsCenter.ControlPlane.Converger`.

  ## What B-1043 was

  Shipped authoritative on 2026-07-30; between 2026-08-08 and 2026-08-10 it issued
  13 `systemctl restart meilisearch` on several hosts — the SERVING Meili nodes —
  and converged nothing else. Every one was spurious. Two independent causes, both
  fixed above:

  1. The divergence predicate was `state != "active"`, which is true of a unit
     mid-restart. fusebox's meili ZFS transport stops and starts meilisearch on
     each serving host roughly every 30 minutes, so the converger was fighting the
     legitimate owner of that unit's lifecycle (§2.12: one writer per class).
  2. Both ops_center replicas ran the converger, and the Runner's rate limit is
     per-process — so the real floor was one restart per unit per 10 min PER NODE.
     Observed: two replicas restarting a compute host's meilisearch 46 s apart, each
     correctly believing it was within budget.

  The shape of the lesson generalises past this converger: a converge is only safe
  if the class has exactly one writer AND the observation distinguishes "broken"
  from "busy".
  """

  @behaviour OpsCenter.ControlPlane.Converger

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Domain.ManagedService
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Topology

  require Logger

  @stale_after_seconds 600
  @rpc_timeout_ms 30_000
  @max_attempts 3
  @attempts_table :managed_unit_converger_attempts

  # Owned by `Convergers.PatroniMember` and by the RPC transport itself — see the
  # moduledoc. Matched on the unit's base name (no `.service` suffix).
  @never_restart ~w(patroni fusebox)

  # B-1043: systemd states that mean "in flight", not "down". A unit its owner is
  # legitimately restarting passes through these, and restarting it again fights
  # that owner. Every one of the 13 spurious meilisearch restarts on 2026-08-09/10
  # was diagnosed from `activating` or `deactivating` while fusebox's meili ZFS
  # transport was mid-adoption (stop → zfs destroy → zfs clone → start, ~48×/day
  # per serving host). Only settled states — `failed`, `inactive` — are divergences.
  @transitional_states ~w(activating deactivating reloading)

  # B-1043: a divergence must SURVIVE this long before it is converged. The
  # mechanism lives in `Converger.Runner` (B-1044) — this is only the opt-in.
  #
  # The transitional filter above does not close the gap on its own: the adoption
  # leaves meilisearch fully `inactive` for ~3 s, and the host-facts pump samples
  # every ~60 s, so ~5% of adoptions land a settled `inactive` sample — about 2.4
  # spurious restarts per host per day at 48 adoptions. Requiring the divergence to
  # persist across two ticks removes it: 3 seconds cannot survive 2 minutes.
  #
  # The cost is honest and deliberate: a GENUINELY failed unit is now restarted on
  # the second tick rather than the first (~4 min, not ~2). That is the trade
  # B-827's "within one tick" acceptance did not know it was making — and 4 minutes
  # of a dead unit is plainly better than bouncing the serving search index daily.
  @impl true
  def confirm_after_ms, do: to_timeout(minute: 2)

  @impl true
  def name, do: :managed_unit

  @impl true
  def interval_ms, do: to_timeout(minute: 2)

  # See "Bounded attempts". Ten minutes is far longer than any legitimate restart
  # takes and far shorter than a human response time.
  @impl true
  def rate_limit_ms, do: to_timeout(minute: 10)

  @impl true
  def mode, do: Application.get_env(:ops_center, :managed_unit_converger_mode, :shadow)

  @impl true
  def divergence_key(%{unit: unit, server: server}), do: {:managed_unit, unit, server}

  @impl true
  def observe do
    # `authorize?: false` is REQUIRED, not incidental — both resources' first
    # policy is `authorize_if actor_present()` under `access_type :strict`, and a
    # Converger tick has no actor. A bare read returns Forbidden every tick and
    # the converger is permanently inert while looking exactly like a healthy
    # quiet one (the B-772 failure mode, hit for real on the B-768 deploy).
    with {:ok, facts} <- SafeRead.read(HostFact, authorize?: false),
         {:ok, services} <- SafeRead.read(ManagedService, authorize?: false) do
      {:ok, %{facts: facts, services: services, allowed: allowed_by_host(facts)}}
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def diagnose(%{facts: facts, services: services, allowed: allowed}) do
    divergences = diagnose_from(facts, services, allowed)
    keys = Enum.map(divergences, &divergence_key/1)

    # Reset the attempt budget of anything that has recovered, so a unit gets its
    # full allowance back for the next, unrelated failure. Runs here because
    # `diagnose/1` is the only callback that sees the WHOLE current set.
    prune_attempts(keys)

    # The confirmation window (B-1043) is applied by `Converger.Runner` via
    # `confirm_after_ms/0`, including forgetting divergences that have cleared.
    Enum.reject(divergences, &exhausted?/1)
  end

  @impl true
  def converge(%{convergeable: false, unit: unit, server: server}) do
    {:error, {:not_restartable_by_fusebox, unit, server}}
  end

  def converge(%{unit: unit, server: server} = divergence) do
    bump_attempts(divergence_key(divergence))

    case rpc(server, [:restart, base_name(unit)]) do
      :ok ->
        Logger.warning("ManagedUnit converger: restarted #{unit} on #{server} (declared, reported not active)")

        :ok

      other ->
        {:error, {:restart_failed, other}}
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def verify(%{unit: unit, server: server}) do
    # Ask systemd, now, rather than waiting for the ~60s pump — a fact-based
    # verify would read the pre-restart state and call a working converge failed.
    case rpc(server, [:is_active, base_name(unit)]) do
      {:ok, :active} -> :ok
      other -> {:error, {:still_not_active, unit, server, other}}
    end
  rescue
    e -> {:error, e}
  end

  # ---- pure decision core (tested) ----

  @doc """
  From the pumped host facts, the declarations, and each host's allow-list, the
  divergent (unit, host) pairs. Pure.

  `allowed` maps `server_name => [service]` as that host reports it. A host
  MISSING from the map could not be asked, and every unit on it is marked
  `convergeable: false` — declining is the safe direction.
  """
  @spec diagnose_from([map()], [map()], %{optional(String.t()) => [String.t()]}) :: [map()]
  def diagnose_from(facts, services, allowed \\ %{}) do
    fresh = Enum.filter(facts, &fresh?/1)

    for service <- services,
        declared_host_unit?(service),
        fact <- fresh,
        declared_for_host?(service, fact.server_name),
        state = reported_state(fact, service.name),
        not is_nil(state),
        state != "active",
        state not in @transitional_states do
      %{
        unit: service.name,
        server: fact.server_name,
        state: state,
        criticality: Map.get(service, :criticality, :normal),
        recovery: Map.get(service, :recovery),
        convergeable: restartable?(service.name, Map.get(allowed, fact.server_name))
      }
    end
  end

  @doc "A declared, enabled `:host_unit` this converger is allowed to own."
  @spec declared_host_unit?(map()) :: boolean()
  def declared_host_unit?(%{kind: :host_unit, enabled: true, name: name}), do: base_name(name) not in @never_restart

  def declared_host_unit?(_), do: false

  @doc """
  Whether THIS HOST's fusebox permits restarting this unit.

  `nil` for `allowed` means the host could not be asked, which yields `false`:
  "I do not know whether I am allowed" must never be treated as "I am allowed".
  See the moduledoc on why a `false` is surfaced rather than dropped.
  """
  @spec restartable?(String.t(), [String.t()] | nil) :: boolean()
  def restartable?(_name, nil), do: false

  def restartable?(name, allowed) when is_list(allowed) do
    base = base_name(name)

    base in allowed or String.starts_with?(base, "fusebox")
  end

  @doc "`haproxy.service` -> `haproxy`; fusebox's allow-list is suffix-less."
  @spec base_name(String.t()) :: String.t()
  def base_name(name), do: String.replace_suffix(name, ".service", "")

  # nil when the host does not report this unit at all. Fusebox omits units whose
  # LoadState is `not-found`, so absence means "not part of this host class" —
  # NOT "down". Treating it as down would accuse a build host of lacking a
  # compute-only unit on every tick.
  defp reported_state(fact, unit) do
    fact.services
    |> Kernel.||(%{})
    |> Map.get("units", %{})
    |> case do
      m when is_map(m) -> Map.get(m, unit)
      _ -> nil
    end
  end

  defp fresh?(%{collected_at: %DateTime{} = ts}),
    do: DateTime.diff(DateTime.utc_now(), ts, :second) < @stale_after_seconds

  defp fresh?(_), do: false

  defp declared_for_host?(%{hosts: []}, _server), do: true
  defp declared_for_host?(%{hosts: hosts}, server) when is_list(hosts), do: server in hosts
  defp declared_for_host?(_s, _server), do: false

  # One RPC per FUSEBOX host per tick (2-minute interval). The alternative is a
  # copy in this repo, which B-850 removed after it was wrong within a day.
  #
  # B-959: ask the hosts that RUN fusebox, not every host that reported a fact.
  # Those are different sets and the difference is not an edge case: the db voter is a
  # `db_voters` host, so the mesh/base/falco/victorialogs plays iterate it and it
  # legitimately reports managed units, while it has never run fusebox and never
  # will. Keying off "has facts" therefore RPC'd a node that is correctly absent
  # from the cluster, twice every tick, from both ops_center nodes — reported by
  # an operator as ops_center "fighting over who is the leader", which it was not.
  #
  # The failure was harmless and permanent, which is the bad combination: a nil
  # allow-list means "cannot ask" and declines to converge, so nothing broke,
  # nothing self-corrected, and the error stream trained its readers to ignore a
  # channel that would have to carry a real fusebox outage one day.
  #
  # If the fleet cannot be read we do NOT fall back to every host — that is the
  # guess this is removing. Skip the tick; the next one is 2 minutes away.
  defp allowed_by_host(facts) do
    case Server.fusebox_backed_names() do
      {:ok, fusebox_hosts} ->
        facts
        |> rpc_targets(fusebox_hosts)
        |> Map.new(fn server -> {server, fetch_allowed(server)} end)
        |> Enum.reject(fn {_server, allowed} -> is_nil(allowed) end)
        |> Map.new()

      {:error, reason} ->
        Logger.warning("ManagedUnit: cannot read host capabilities, skipping allow-list: #{inspect(reason)}")

        %{}
    end
  end

  @doc """
  Which hosts this tick will RPC: those that reported facts AND run fusebox.

  Pure and public so the intersection is testable without a live RPC seam —
  `fusebox_rpc/5` calls `:rpc.call` directly, so the only way to assert "server3
  is never dialled" is to assert on the set before anything dials it.
  """
  def rpc_targets(facts, fusebox_hosts) do
    facts
    |> Enum.map(& &1.server_name)
    |> Enum.uniq()
    |> Enum.filter(&MapSet.member?(fusebox_hosts, &1))
  end

  defp fetch_allowed(server) do
    case FirecrackerManager.fusebox_rpc(
           Topology.fusebox_node(server),
           Fusebox.Systemd,
           :allowed_services,
           [],
           @rpc_timeout_ms
         ) do
      list when is_list(list) ->
        list

      other ->
        # An older fusebox has no allowed_services/0 and answers :undef. That is
        # "cannot ask", not "allows nothing new" — both land on declining, which
        # is what makes the rollout order irrelevant.
        Logger.debug("ManagedUnit: could not read #{server} allow-list: #{inspect(other)}")

        nil
    end
  rescue
    _ -> nil
  end

  defp rpc(server, args) do
    FirecrackerManager.fusebox_rpc(
      Topology.fusebox_node(server),
      Fusebox.Systemd,
      :action,
      args,
      @rpc_timeout_ms
    )
  end

  # ---- attempt budget ----
  #
  # Lives in an ETS table owned by this converger's Runner process. If the Runner
  # restarts the budget resets, which fails toward retrying — the safe direction
  # for a table whose only job is to stop an endless loop.

  defp table do
    case :ets.whereis(@attempts_table) do
      :undefined -> :ets.new(@attempts_table, [:named_table, :set, :public])
      tid -> tid
    end
  end

  defp bump_attempts(key), do: :ets.update_counter(table(), key, 1, {key, 0})

  defp exhausted?(divergence) do
    key = divergence_key(divergence)

    case :ets.lookup(table(), key) do
      [{^key, n}] when n >= @max_attempts ->
        Logger.warning(
          "ManagedUnit converger: #{inspect(key)} has had #{n} restarts without recovering — " <>
            "not restarting again; this needs a human (alert stays open)"
        )

        true

      _ ->
        false
    end
  end

  defp prune_attempts(current_keys) do
    live = MapSet.new(current_keys)

    table()
    |> :ets.tab2list()
    |> Enum.each(fn {key, _n} ->
      if !MapSet.member?(live, key), do: :ets.delete(table(), key)
    end)
  end
end
