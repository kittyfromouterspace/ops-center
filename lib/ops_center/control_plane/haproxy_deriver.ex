defmodule OpsCenter.ControlPlane.HAProxyDeriver do
  @moduledoc """
  Continuously derives HAProxy backend lists from declared project state
  and pushes them to every Fusebox node.

  This is the architectural counterpart spelled out in
  `docs/future-architecture.md` §3:

      HAProxy config — Today: Written at deploy time. New role:
      Continuously derived from `ReplicaState` rows where
      `health == :ok`.

  The current legacy path writes the snippet inside `apply_version`,
  which means HAProxy state is stale until the next deploy. This module
  is purely additive: it re-pushes the canonical service definition
  whenever:

    * A heartbeat lands (`:replicas` PubSub),
    * An intent changes (`:intents` PubSub — replica_servers / domains
      etc. shift),
    * A 30s safety-net tick fires.

  The actual content shape is unchanged — it still calls
  `OpsCenter.Infrastructure.HAProxyConfigSync.sync_domains/1`, which
  knows how to compose the local + peer DNAT backend list. The
  *triggering mechanism* is what's new.

  ## Modes

  Controlled by `Application.get_env(:ops_center, :haproxy_deriver_mode)`:

    * `:disabled` (default) — supervisor does not start the GenServer.
    * `:shadow` — the GenServer runs but only logs the projects it
      *would* sync. Use this for one-tick observability before
      enabling.
    * `:authoritative` — pushes service defs.

  Modes are read at runtime per tick, so an operator can flip the
  config knob and the next tick (≤30s) reflects the new mode without
  restart.
  """

  use GenServer

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Infrastructure.HAProxyConfigSync
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query
  require Logger

  @default_interval_ms 30_000
  @debounce_ms 250

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    # B-011: route all Ash queries through the control-plane pool.
    OpsCenter.ControlPlane.activate_pool()

    interval = Keyword.get(opts, :interval_ms, @default_interval_ms)
    subscribe? = Keyword.get(opts, :subscribe?, true)

    if subscribe? do
      Broadcaster.subscribe(:replicas)
      Broadcaster.subscribe(:intents)
    end

    schedule_tick(interval)

    # `last_fingerprints` caches a per-project hash of the inputs that
    # actually shape the HAProxy service def (slug, vm_ip, port,
    # target_servers, domains, health_path). When a PubSub event arrives
    # but those inputs haven't changed, we skip the RPC entirely. This
    # is the OpsCenter-side counterpart to the fusebox-side content-diff
    # in `Fusebox.HAProxy.register_service` (post-2026-05-03 hardening) —
    # belt and suspenders against the reload storm that took down the
    # public domain. Saves both the cross-VXLAN RPC and any downstream
    # work fusebox would have done.
    {:ok,
     %{
       interval: interval,
       debounce_ref: nil,
       pending_projects: MapSet.new(),
       last_fingerprints: %{},
       tick_count: 0
     }}
  end

  # B-087: the fingerprint cache (`last_fingerprints`) tracks whether a
  # project's INPUTS changed, not whether each node actually carries the
  # right config. A node whose snippet drifted *without* an input change —
  # a silently-failed `register_service`, a node that was down during the
  # one sync, or a stale `<slug>.cfg` left by the per-server-naming
  # migration — is skipped forever (fp unchanged). On 2026-06-13 this left
  # a compute host missing the `api.app.example.com`/`mta-sts` ACLs → edge 503s. Every
  # Nth periodic tick we drop the cache so every project re-pushes from
  # scratch, self-healing drift. Cheap by construction: fusebox's
  # `register_service` only reloads HAProxy when the rendered content
  # actually changes, so a forced re-push of identical config is a wire no-op.
  @force_resync_every_ticks 20

  @impl true
  def handle_info(:periodic_tick, %{interval: interval} = state) do
    schedule_tick(interval)

    tick_count = state.tick_count + 1

    state =
      if rem(tick_count, @force_resync_every_ticks) == 0 do
        Logger.info("HAProxyDeriver: forced full re-sync (cache drop) at tick #{tick_count}")
        %{state | tick_count: tick_count, last_fingerprints: %{}}
      else
        %{state | tick_count: tick_count}
      end

    # B-625: routing Converger divergence-reconcile (manifest §2.12/§3.8). Runs
    # BEFORE sync so an invalidated fingerprint re-pushes this same tick.
    state = reconcile_divergence(state)
    new_state = sync_all_projects(state)
    # B-604: reconcile the runtime domain→backend map on every edge (static-edge
    # only; a dormant no-op otherwise). Retires the per-domain snippet + reload
    # for routing once the B-605 cutover flips the toggle.
    HAProxyConfigSync.sync_domain_maps()
    {:noreply, new_state}
  end

  @impl true
  def handle_info({:debounced_sync, projects}, state) do
    new_state = sync_projects(projects, state)
    {:noreply, %{new_state | debounce_ref: nil, pending_projects: MapSet.new()}}
  end

  @impl true
  def handle_info({:replicas, payload}, state) when is_map(payload) do
    case Map.get(payload, :project_id) do
      nil -> {:noreply, state}
      pid -> {:noreply, queue(state, pid)}
    end
  end

  @impl true
  def handle_info({:intents, payload}, state) when is_map(payload) do
    case Map.get(payload, :project_id) do
      nil -> {:noreply, state}
      pid -> {:noreply, queue(state, pid)}
    end
  end

  # Stray PubSub messages we don't care about (other shapes, other topics).
  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  defp queue(state, project_id) do
    pending = MapSet.put(state.pending_projects, project_id)
    if state.debounce_ref, do: Process.cancel_timer(state.debounce_ref)
    ref = Process.send_after(self(), {:debounced_sync, pending}, @debounce_ms)
    %{state | pending_projects: pending, debounce_ref: ref}
  end

  defp schedule_tick(ms), do: Process.send_after(self(), :periodic_tick, ms)

  ## Sync paths

  defp sync_all_projects(state) do
    case SafeRead.read(Project, authorize?: false) do
      {:ok, projects} ->
        do_sync(projects, state, "periodic")

      {:error, reason} ->
        Logger.warning("HAProxyDeriver: failed to list projects reason=#{inspect(reason)}")
        state
    end
  end

  defp sync_projects(project_ids, state) when is_struct(project_ids, MapSet) do
    ids = MapSet.to_list(project_ids)

    case SafeRead.read(Project, authorize?: false) do
      {:ok, all} ->
        affected = Enum.filter(all, &(&1.id in ids))
        do_sync(affected, state, "pubsub")

      {:error, reason} ->
        Logger.warning("HAProxyDeriver: failed to list projects reason=#{inspect(reason)}")
        state
    end
  end

  defp do_sync(projects, state, source) do
    case mode() do
      :disabled ->
        state

      :shadow ->
        Enum.each(projects, fn project ->
          if syncable?(project) do
            Logger.info(
              "HAProxyDeriver SHADOW would sync project=#{project.slug} source=#{source} target_servers=#{inspect(project.target_servers)}"
            )
          end
        end)

        state

      :authoritative ->
        # Part C (B-229/B-324): while a swap is in flight for a project, its
        # routing is OWNED by the phased-swap state machine, which repoints
        # be_<slug> only after `swap_health_check_new` confirms the new VM's app
        # actually serves /health. The deriver derives addresses from the host
        # pump's `observed_ip`, which flips to the new VM the instant firecracker
        # is up — BEFORE the app binds :4000. Re-deriving mid-swap repoints the
        # serving slot onto a pump-up-but-app-dead VM (the 2026-06-22 leak that
        # marked s4 down while the new blog VM was still booting). Defer those
        # projects; the periodic tick re-converges once the swap row closes.
        swapping = projects_with_open_swaps()

        Enum.reduce(projects, state, fn project, acc ->
          if MapSet.member?(swapping, project.id) do
            Logger.debug("HAProxyDeriver: deferring sync project=#{project.slug} — swap in flight (Part C)")

            acc
          else
            sync_one(project, acc, source)
          end
        end)
    end
  end

  # B-473: the Part-C defer MUST be bounded by swap age. A swap_attempt that
  # never closes — a stuck `:drain_when_idle` drain, a hand-reaped VM, a swap
  # that crashed mid-flight — would otherwise freeze the project's routing
  # FOREVER: the deriver keeps deferring, so `be_<slug>` stays pinned at
  # whatever IPs it carried when the swap opened. On 2026-07-06 a stuck
  # example_app web swap left `be_example_app` at the OUTGOING VMs' IPs; reaping
  # those VMs then 503'd the edge, and neither the periodic tick nor a full
  # cache-drop re-sync recovered it (the project stayed deferred). Only defer
  # FRESH swaps still inside the normal swap window; past that the new VM is
  # already serving (swap_health_check_new long since passed — even a long
  # drain keeps the NEW VM serving while the OLD one drains), so re-asserting
  # routing from the live `observed_ip` is strictly safer than a stale-to-dead
  # backend. The window comfortably exceeds a healthy swap's start→haproxy
  # repoint but is far under the drain force-reap budget.
  @swap_defer_max_age_seconds 600

  # Project ids with a RECENT open (un-ended) swap_attempt. Fail-safe: on any
  # read error return the empty set, so a transient DB hiccup degrades to the
  # pre-Part-C behaviour (sync everything) rather than freezing all routing.
  # Public (@doc false) for unit-testing the Part C swap-defer gate.
  @doc false
  @spec projects_with_open_swaps() :: MapSet.t()
  def projects_with_open_swaps do
    cutoff = DateTime.shift(DateTime.utc_now(), second: -@swap_defer_max_age_seconds)

    SwapAttempt
    |> Ash.Query.filter(is_nil(ended_at) and started_at > ^cutoff)
    |> SafeRead.read(authorize?: false)
    |> case do
      {:ok, attempts} -> MapSet.new(attempts, & &1.project_id)
      {:error, _} -> MapSet.new()
    end
  end

  defp sync_one(project, state, source) do
    if syncable?(project) do
      fp = fingerprint(project)
      previous = Map.get(state.last_fingerprints, project.id)

      if fp == previous do
        # Inputs unchanged. Skip the cross-VXLAN RPC entirely. The
        # 2026-05-03 reload storm fired thousands of these — every
        # heartbeat queued a sync; every sync wrote the same content
        # and made fusebox reload HAProxy. With this check, only
        # genuine intent/replica-set changes hit the wire.
        state
      else
        case HAProxyConfigSync.sync_domains(project) do
          :ok ->
            Logger.debug("HAProxyDeriver synced project=#{project.slug} source=#{source} fp_changed=true")

            %{state | last_fingerprints: Map.put(state.last_fingerprints, project.id, fp)}

          {:error, reason} ->
            Logger.warning("HAProxyDeriver sync failed project=#{project.slug} reason=#{inspect(reason)}")

            # Don't cache on failure — next event should retry.
            state
        end
      end
    else
      state
    end
  end

  # The set of fields that actually shape the HAProxy service def, hashed
  # for cheap equality. If any of these changes the service def needs to
  # be re-pushed; if none changes, the call would be a no-op anyway.
  # Mirrors the inputs that `HAProxyConfigSync.sync_domains/1` reads.
  # Note: vm_ip is intentionally excluded — post-2026-05-23 tenant projects
  # have vm_ip: nil and use hash-derived observed_ip from ReplicaState instead.
  defp fingerprint(project) do
    replica_versions = HAProxyConfigSync.fetch_replica_versions(project.id)
    replica_ips = HAProxyConfigSync.fetch_replica_ips(project)

    :erlang.phash2({
      project.slug,
      project.port,
      project.target_servers,
      project.domains,
      Map.get(project, :additional_domains),
      project.health_path,
      replica_versions,
      replica_ips
    })
  end

  # vm_ip is only set for static-IP projects (ops_center watchdog). Tenant
  # projects (network_id: nil) use hash-derived observed_ip from ReplicaState,
  # so we must not gate on vm_ip here.
  # B-087: Fusebox authors `be_ops_center` from its own host/cluster ground
  # truth (`Fusebox.OpsCenterBackendPump` → `register_ops_center_cluster`), so
  # the deriver must NOT also write it — two writers under the same snippet id
  # race via prune-other-backend and render asymmetrically per edge (the
  # 2026-06-09 an old host-only-local-replica bug). Excluding ops_center here makes
  # Fusebox the single writer of that one backend (manifest §2.8 amendment); the
  # deriver remains authoritative for every tenant backend.
  defp syncable?(%{slug: "ops_center"}), do: false

  # B-278 #2 / B-141: http-less projects (`:heartbeat` health) serve no HTTP, so
  # they get no HAProxy backend. Authoring one for a heartbeat builder fails (the
  # backend's HTTP health check never passes); on a build host with no HAProxy at
  # all it errors `:eacces` on /etc/haproxy/services.d every tick (example_app_build
  # on a build host). Skip them — the build/ingest/build_agent VMs are reached directly,
  # not via HAProxy.
  defp syncable?(%{health_check_strategy: s}) when s in [:heartbeat, "heartbeat"], do: false

  defp syncable?(project) do
    # B-087 Phase 2: a slug Fusebox authors as sole writer (from its own cluster
    # ground truth) is EXCLUDED here — the same single-writer reason as ops_center.
    # This list MUST match fusebox's `:fusebox_authored_backends`; a per-slug
    # cutover flips both. Empty by default → deriver authors every tenant backend
    # (Phase 1 behavior).
    if is_binary(Map.get(project, :slug)) and project.slug in fusebox_authored_backends() do
      false
    else
      project.target_servers not in [nil, []]
    end
  end

  # B-087 Phase 2: slugs whose HAProxy backend Fusebox authors (must equal
  # fusebox's `:fusebox_authored_backends`).
  defp fusebox_authored_backends do
    Application.get_env(:ops_center, :fusebox_authored_backends, [])
  end

  ## Mode

  # B-625: routing Converger divergence-reconcile. OBSERVES the loaded HAProxy
  # truth (§1.4) and, when a MANAGED tenant backend's aggregate line is DOWN
  # (loaded routing diverged from desired — the false-cached-success class that
  # 503'd app.example.com 2026-07-15: sync_domains returned :ok but the reload did
  # not take during concurrent fusebox churn, and the fingerprint cached the lie),
  # INVALIDATES that project's cached fingerprint so the very next sync re-pushes
  # it — turning the blind 10-min full re-sync into a targeted ~1-tick heal.
  # Shadow-first (default logs; :act drops the fingerprint). Excludes mid-swap
  # projects (a DOWN backend is a legitimate transient inside a swap's own routing
  # window). Fully fail-soft: never crash the deriver tick.
  defp reconcile_divergence(state) do
    if divergence_mode() == :disabled do
      state
    else
      with {:ok, projects} <- SafeRead.read(Project, authorize?: false),
           managed = MapSet.new(Enum.filter(projects, &syncable?/1), & &1.slug),
           %{backends: backends} <- OpsCenter.HAProxyStatus.gather() do
        do_reconcile_divergence(
          stale_backends(backends, managed, open_swap_slugs(projects)),
          projects,
          state
        )
      else
        _ -> state
      end
    end
  rescue
    e ->
      Logger.debug("HAProxyDeriver divergence-reconcile failed (non-fatal): #{inspect(e)}")
      state
  catch
    _, _ -> state
  end

  defp do_reconcile_divergence([], _projects, state), do: state

  defp do_reconcile_divergence(slugs, projects, state) do
    if divergence_mode() == :act do
      ids = projects |> Enum.filter(&(&1.slug in slugs)) |> Enum.map(& &1.id)

      Logger.warning(
        "HAProxyDeriver divergence-reconcile: backend(s) #{inspect(slugs)} DOWN while managed + not-swapping — forcing re-sync (B-625)"
      )

      %{state | last_fingerprints: Map.drop(state.last_fingerprints, ids)}
    else
      Logger.info(
        "HAProxyDeriver divergence (shadow): backend(s) #{inspect(slugs)} DOWN while managed + not-swapping — would force re-sync (B-625)"
      )

      state
    end
  end

  defp open_swap_slugs(projects) do
    swap_ids = projects_with_open_swaps()
    projects |> Enum.filter(&MapSet.member?(swap_ids, &1.id)) |> MapSet.new(& &1.slug)
  end

  @doc false
  # Pure core (B-625): managed tenant backends (`be_<slug>`) whose aggregate
  # `BACKEND` line is DOWN in the loaded HAProxy state, excluding projects mid-swap
  # — the routing-divergence signal (loaded routing != desired). Public for tests.
  @spec stale_backends([map()], MapSet.t(), MapSet.t()) :: [String.t()]
  def stale_backends(backends, managed_slugs, open_swap_slugs) do
    backends
    |> Enum.filter(fn
      %{"backend" => "be_" <> slug, "svname" => "BACKEND", "status" => "DOWN"} ->
        MapSet.member?(managed_slugs, slug) and not MapSet.member?(open_swap_slugs, slug)

      _ ->
        false
    end)
    |> Enum.map(fn %{"backend" => "be_" <> slug} -> slug end)
    |> Enum.uniq()
  end

  @doc false
  # Divergence-reconcile mode (B-625): :disabled | :shadow (log only, default) |
  # :act (invalidate stale fingerprints). Its own off-switch per manifest §1.6.
  @spec divergence_mode() :: :disabled | :shadow | :act
  def divergence_mode do
    case Application.get_env(:ops_center, :haproxy_divergence_reconcile, :shadow) do
      m when m in [:disabled, :shadow, :act] -> m
      _ -> :shadow
    end
  end

  @doc """
  Current operating mode. Read per tick so operator config flips take
  effect within `@default_interval_ms`.
  """
  @spec mode() :: :disabled | :shadow | :authoritative
  def mode do
    case Application.get_env(:ops_center, :haproxy_deriver_mode, :disabled) do
      mode when mode in [:disabled, :shadow, :authoritative] -> mode
      _ -> :disabled
    end
  end
end
