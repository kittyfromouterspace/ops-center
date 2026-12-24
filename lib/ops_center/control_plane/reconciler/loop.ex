defmodule OpsCenter.ControlPlane.Reconciler.Loop do
  @moduledoc """
  Reactive reconciliation loop.

  A single GenServer that subscribes to `:intents` and `:replicas`
  PubSub topics, debounces rapid bursts, and re-evaluates the affected
  (project, server) pairs. Holds an in-memory cache of the last
  `Decision.decision` per pair and only writes a new
  `ReconcilerDecision` row when the decision actually changes.

  Why a single GenServer rather than one per (project, server):

    * Number of pairs is small (≤ a few dozen across all projects).
    * A single proc with a debounce-timer map is simpler to reason about
      than a DynamicSupervisor of many short-lived workers.
    * If we ever scale past hundreds of pairs we can split the cache
      across processes by hashing — same module, more instances.

  ## Spin-loop prevention

  The Loop subscribes to `:replicas` for external signals (heartbeats,
  peer health). It also broadcasts to `:replicas` after each decision.
  Without guards this creates a tight loop: evaluate → broadcast →
  self-receive → schedule → evaluate → … Three mechanisms prevent it:

  1. **Self-broadcast filter** — `handle_info({:replicas, %{event:
     :reconciler_decision}})` (non-converged) is ignored. Only
     `:converged` and external signals trigger re-evaluation.

  2. **Per-pair rate limit** (`@min_eval_interval_ms`) — even if
     external PubSub events arrive in a burst, the same pair is
     evaluated at most once per 5 seconds. The periodic tick (30s)
     and ShadowRun (60s) cover the steady-state.

  3. **Timer-phase cache** — `swap_drain` is not an actuator command;
     it advances on wall-clock expiry. Including it in `command_decisions`
     forced a cache bypass on every tick, producing hundreds of
     rows/second. It is now cached like a state observation.
     `swap_wait_haproxy` (B-028) IS a command decision — the actuator
     calls Fusebox.haproxy_converge and must succeed before advancing.

  See `docs/future-architecture.md` and `docs/manifest.md` §3.4.
  """

  use GenServer

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.Composition
  alias OpsCenter.ControlPlane.Placements
  alias OpsCenter.ControlPlane.Reconciler
  alias OpsCenter.ControlPlane.Reconciler.Actuator
  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: FuseboxActuator
  alias OpsCenter.ControlPlane.Reconciler.Decision
  alias OpsCenter.ControlPlane.Reconciler.Dispatch
  alias OpsCenter.ControlPlane.Reconciler.SwapBook
  alias OpsCenter.ControlPlane.ReplicaCpu
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenter.Topology

  require Ash.Query
  require Logger

  @debounce_ms 250
  # Minimum interval between consecutive evaluations of the same
  # (project, server) pair. Without this the reactive loop can spin
  # at ~4 Hz (debounceMs) when a non-converging command decision
  # broadcasts to :replicas, the Loop's own subscription re-triggers
  # evaluate_pair, which persists another decision row and broadcasts
  # again. The periodic tick (30s) and the 1-minute ShadowRun provide
  # sufficient liveness; 5s is fast enough for convergence without
  # flooding the DB.
  @min_eval_interval_ms 5_000
  # Periodic re-evaluation in case PubSub missed an event. 30s is enough
  # to surface drift well before the 1-minute Oban shadow runner.
  @periodic_ms 30_000

  defmodule State do
    @moduledoc false
    # last_decision: %{{project_id, server_id, placement_name} => {decision_atom, desired_version, desired_config_hash, swap_phase}}
    # debounce_timers: %{{project_id, server_id, placement_name} => timer_ref}
    # last_evaluated_at: %{{project_id, server_id, placement_name} => DateTime.t()} — rate-limit per placement (B-410)
    # failures: %{{project_id, server_id, placement_name} => {cache_entry, error_string, count, last_attempt_ms}}
    #   B-731: backoff for a command decision that keeps failing the SAME way.
    #   Keyed on the full cache_entry (decision, desired_version, config_hash,
    #   swap_phase) so ANY change to what we are trying to do resets it — a new
    #   deploy must never inherit the previous target's backoff.
    # apply_failures: %{key => %{config_hash, attempts, failed_at_ms}}
    #   B-8: the last in-place apply_config that failed in migrate/restart, kept
    #   across the in-flight ticks that follow it (which clear `failures`).
    defstruct last_decision: %{},
              debounce_timers: %{},
              last_evaluated_at: %{},
              failures: %{},
              apply_failures: %{},
              subscribed?: false
  end

  ## Public API

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    init_opts = %{
      subscribe?: Keyword.get(opts, :subscribe?, true),
      seed?: Keyword.get(opts, :seed?, true)
    }

    if is_nil(name) do
      GenServer.start_link(__MODULE__, init_opts)
    else
      GenServer.start_link(__MODULE__, init_opts, name: name)
    end
  end

  @doc """
  Force an immediate re-evaluation of all pairs. Bypasses the debounce.
  Used by tests and the periodic tick.
  """
  def reevaluate_all(server \\ __MODULE__) do
    GenServer.call(server, :reevaluate_all)
  end

  @doc """
  Inspect the current decision cache. Diagnostic only.
  """
  def cache(server \\ __MODULE__) do
    GenServer.call(server, :cache)
  end

  ## GenServer

  @impl true
  def init(%{subscribe?: subscribe?, seed?: seed?}) do
    # B-011: route all Ash queries through the control-plane pool.
    # Disabled in test (config :control_plane_pool) to keep the sandbox
    # on the main repo.
    OpsCenter.ControlPlane.activate_pool()

    if subscribe? do
      Broadcaster.subscribe(:replicas)
      Broadcaster.subscribe(:intents)
      schedule_periodic()
    end

    if seed?, do: send(self(), :reevaluate_all)

    {:ok, %State{subscribed?: subscribe?}}
  end

  @impl true
  def handle_info({:replicas, %{event: :reconciler_decision, decision: :converged, project_id: pid}}, state) do
    {:noreply, schedule_for_project(state, pid)}
  end

  # Ignore the loop's own non-converged decision broadcasts to prevent
  # the spin loop: evaluate_pair → broadcast(:replicas) → this handler →
  # schedule_for_pair → debounce → evaluate_pair → broadcast → …
  # Only external signals (heartbeats, intent changes) and :converged
  # (which means swap finished and other servers may need to ungate)
  # should re-trigger evaluation.
  def handle_info({:replicas, %{event: :reconciler_decision}}, state), do: {:noreply, state}

  def handle_info({:replicas, payload}, state) do
    {:noreply, schedule_for_pair(state, payload)}
  end

  def handle_info({:intents, %{project_id: pid}}, state) do
    {:noreply, schedule_for_project(state, pid)}
  end

  def handle_info({:reevaluate, project_id, server_id, placement_name}, state) do
    state = drop_timer(state, {project_id, server_id, placement_name})
    {:noreply, evaluate_pair(state, project_id, server_id, placement_name, rate_limit?: true)}
  end

  def handle_info(:reevaluate_all, state) do
    {:noreply, do_reevaluate_all(state)}
  end

  def handle_info(:periodic_tick, state) do
    schedule_periodic()
    new_state = do_reevaluate_all(state)
    emit_loop_heartbeat()
    {:noreply, new_state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_call(:reevaluate_all, _from, state) do
    {:reply, :ok, do_reevaluate_all(state)}
  end

  def handle_call(:cache, _from, state) do
    {:reply, state.last_decision, state}
  end

  ## Internals

  defp schedule_periodic do
    Process.send_after(self(), :periodic_tick, @periodic_ms)
  end

  # Unconditional liveness heartbeat on every periodic tick. The decision
  # cache suppresses per-pair persist calls in fully-converged systems,
  # so the Loop emits zero telemetry when nothing is changing. Without
  # this the ReconcilerWatchdog depends entirely on the ShadowRun (an
  # Oban job) as its sole heartbeat source — a DB hiccup that kills
  # ShadowRun jobs for 5+ minutes would fire ReconcilerSilent on a
  # healthy cluster. Now the Loop independently bumps the watchdog every
  # 30s regardless of state.
  defp emit_loop_heartbeat do
    :telemetry.execute(
      [:ops_center, :reconciler, :decided],
      %{},
      %{source: :loop_tick, project_id: nil, server_id: nil, decision: :heartbeat}
    )
  end

  defp schedule_for_pair(state, %{project_id: pid, server_id: sid} = payload) when is_binary(pid) and is_binary(sid) do
    # B-410: a replica signal carries its placement_name (B-408 heartbeat key);
    # pre-co-location heartbeats omit it → "default".
    debounce(state, pid, sid, Map.get(payload, :placement_name) || "default")
  end

  defp schedule_for_pair(state, _other), do: state

  defp schedule_for_project(state, project_id) do
    # Find every (project_id, server_id, placement_name) triple that has an
    # intent or a replica row matching this project, and re-evaluate each.
    #
    # Never crash on a transient DB error here — a `{:ok, _} = Ash.read(...)`
    # pattern-match failure under DB pool pressure put us into a
    # crash-restart loop on 2026-05-03 that ddos'd Patroni from inside
    # OpsCenter. Treat read failure as "skip this project this tick" and
    # let the next PubSub event or periodic_tick try again.
    observed_triples =
      case ReplicaState |> Ash.Query.filter(project_id == ^project_id) |> safe_read() do
        {:ok, replicas} -> Enum.map(replicas, &{&1.server_id, &1.placement_name || "default"})
        {:error, _} -> []
      end

    # Also include any servers named in the intent's replica_servers, even if
    # no ReplicaState exists yet (so :await_heartbeat shows up). These are the
    # rolling-deploy ("default") placements; composition-named placements ride
    # the periodic sweep (do_reevaluate_all), which sees the full desired set.
    intent_triples = Enum.map(intent_server_ids(project_id), &{&1, "default"})

    observed_triples
    |> Enum.concat(intent_triples)
    |> Enum.uniq()
    |> Enum.reduce(state, fn {sid, pname}, acc -> debounce(acc, project_id, sid, pname) end)
  end

  defp intent_server_ids(project_id) do
    case ProjectIntent |> Ash.Query.filter(project_id == ^project_id) |> safe_read_one() do
      {:ok, %{replica_servers: names}} when is_list(names) ->
        case safe_read(Server) do
          {:ok, servers} ->
            servers
            |> Enum.filter(&(&1.name in names))
            |> Enum.map(& &1.id)

          _ ->
            []
        end

      _ ->
        []
    end
  end

  # Crash-proof wrappers — delegate to the shared OpsCenter.Ash.SafeRead
  # module (Backlog B-006). Local wrappers kept to preserve call-site
  # ergonomics; any DB error surfaces as `{:error, reason}` instead of
  # raising. Manifest §1.5 self-healing.
  defp safe_read(query_or_module), do: SafeRead.read(query_or_module, authorize?: false)

  defp safe_read_one(query_or_module), do: SafeRead.read_one(query_or_module, authorize?: false)

  # B-122 #1: true when a build is actively in flight on the builder.
  #
  # B-1209: this used to require `updated_at` fresher than 300 s. The builder
  # only touches the row at step boundaries and when a step prints output, so a
  # step that runs quietly for more than 5 minutes (a NIF/cargo compile, the
  # release tarball) read as "no build running". On 2026-08-21 that let
  # build_agent self-deploy 22 minutes into a example_app compile and leave a
  # 0-byte NIF in the shared cache, which crash-looped ops_center for ~90 min.
  #
  # Liveness now means what StaleBuildReaper means: a `:building` row claimed
  # inside the reaper's age bound, read from the reaper so the two cannot drift
  # apart. A dead builder still self-heals: the reaper fails its row (age bound,
  # or the orphan path when the claiming VM is gone), which releases this guard,
  # and the hold itself is capped by Reconciler's build_quiesce_max_seconds.
  #
  # Public (@doc false) so the INPUT to the guard is testable. The decider half
  # was always covered; this half was not, which is why the bug survived.
  @doc false
  def build_in_flight? do
    cutoff =
      DateTime.shift(DateTime.utc_now(),
        second: -OpsCenter.Jobs.StaleBuildReaper.stale_after_seconds()
      )

    query =
      OpsCenter.Domain.BuildQueue
      |> Ash.Query.filter(status == :building and claimed_at > ^cutoff)
      |> Ash.Query.limit(1)

    case safe_read(query) do
      {:ok, [_ | _]} -> true
      _ -> false
    end
  end

  defp debounce(state, project_id, server_id, placement_name) do
    key = {project_id, server_id, placement_name}

    state =
      case Map.get(state.debounce_timers, key) do
        nil ->
          state

        ref ->
          Process.cancel_timer(ref)
          %{state | debounce_timers: Map.delete(state.debounce_timers, key)}
      end

    ref =
      Process.send_after(
        self(),
        {:reevaluate, project_id, server_id, placement_name},
        @debounce_ms
      )

    %{state | debounce_timers: Map.put(state.debounce_timers, key, ref)}
  end

  defp drop_timer(state, key) do
    %{state | debounce_timers: Map.delete(state.debounce_timers, key)}
  end

  defp do_reevaluate_all(state) do
    with {:ok, intents} <- safe_read(ProjectIntent),
         {:ok, servers} <- safe_read(Server),
         {:ok, projects} <- safe_read(Project),
         {:ok, replicas} <- safe_read(ReplicaState) do
      server_by_name = Map.new(servers, &{&1.name, &1})
      project_by_id = Map.new(projects, &{&1.id, &1})
      # B-410: keep the placement_name with each observed replica so a co-located
      # pair (two same-slug VMs on one host) is two distinct evaluation units.
      observed_by_project =
        Enum.group_by(replicas, & &1.project_id, &{&1.server_id, &1.placement_name || "default"})

      Enum.reduce(intents, state, fn intent, acc ->
        # B-396/B-410: sweep the UNION of (a) the DESIRED placements and (b) the
        # OBSERVED placements (replica rows), so a placement DROPPED from the
        # desired set is still re-evaluated by the periodic tick (→ :unplace),
        # not only reactively. Each entry is a `(server_id, placement_name)`
        # triple. In the steady state (no composition, every replica on a desired
        # server, placement_name "default") this equals today's per-server sweep.
        project = Map.get(project_by_id, intent.project_id)

        desired =
          desired_placements(project, intent, server_by_name)

        leftover = Map.get(observed_by_project, intent.project_id, [])

        (desired ++ leftover)
        |> Enum.uniq()
        # B-151: the rolling gate now lives in do_evaluate_pair (the shared
        # funnel), so the periodic sweep no longer needs to compute/pass it.
        |> Enum.reduce(acc, fn {server_id, placement_name}, acc2 ->
          evaluate_pair(acc2, intent.project_id, server_id, placement_name, [])
        end)
      end)
    else
      {:error, reason} ->
        Logger.warning("Reconciler.Loop: do_reevaluate_all skipped (DB unhealthy): #{inspect(reason)}")

        state
    end
  end

  # B-410: the desired placement set for a project, as `(server_id,
  # placement_name)` triples. When the project declares a composition it is
  # AUTHORITATIVE — each role-spec placement `(server, name)` is its own desired
  # unit, so web@a compute host + ingest@a compute host are two triples on one host (this is
  # what enables co-location). With NO composition (every project today) the
  # desired set is the rolling `replica_servers` as the `"default"` placement —
  # byte-identical to the pre-B-410 per-server sweep. The mixed transition
  # (replica_servers AND a composition during the B-397 cutover) is a cutover
  # concern; here the composition wins once present.
  defp desired_placements(nil, intent, server_by_name), do: default_placements(intent, server_by_name)

  defp desired_placements(project, intent, server_by_name) do
    # B-409: the composition only drives placements once materialization is
    # switched ON for the project (the cutover flag). Until then it is inert —
    # the reconciler yields the rolling replica_servers as "default", exactly
    # today, even if a composition is already authored + visible on /drift.
    if Composition.materialization_enabled?(project) do
      case Composition.expand(project) do
        [] ->
          default_placements(intent, server_by_name)

        placements ->
          placements
          |> Enum.map(fn %{server_name: sn, name: name} ->
            {Map.get(server_by_name, sn), name}
          end)
          |> Enum.reject(fn {server, _name} -> is_nil(server) end)
          |> Enum.map(fn {server, name} -> {server.id, name} end)
      end
    else
      default_placements(intent, server_by_name)
    end
  end

  defp default_placements(intent, server_by_name) do
    (intent.replica_servers || [])
    |> Enum.map(&Map.get(server_by_name, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&{&1.id, "default"})
  end

  @gateable_decisions [:swap_start_new, :apply_config]

  defp apply_rolling_gate(%Decision{decision: d} = decision, true) when d in @gateable_decisions do
    %{
      decision
      | decision: :await_rolling_peer,
        reason: "waiting for earlier replica server to converge"
    }
  end

  defp apply_rolling_gate(decision, _), do: decision

  # B-151 + B-229 #2: rolling-deploy gate. True when an EARLIER-ordered replica
  # server for this project has not yet fully converged to the current
  # desired_version — it has an OPEN swap (phase past :idle), is not :ok, OR is
  # still observed on the old version — in which case THIS server must not start
  # its own swap/apply_config yet, so the peer keeps serving while one replica
  # is mid-swap AND the two never swap concurrently. Order is
  # `intent.replica_servers`; index 0 is never gated (something has to go
  # first), and a fully-dead earlier peer keeps a later one gated on purpose —
  # we will not reap the last serving replica just to deploy.
  #
  # Keyed by `server_id` (not the metadata server name) and self-fetches the
  # server set, so it is correct on every evaluation path. Only does the sibling
  # DB reads for a multi-server project on a non-first server; single-server and
  # index-0 short-circuit with zero extra reads.
  defp earlier_server_not_ready?(%{replica_servers: order, project_id: project_id} = intent, server_id)
       when is_list(order) and length(order) > 1 do
    server_by_name = server_by_name()
    desired = Map.get(intent, :desired_version)
    desired_config = Map.get(intent, :desired_config_hash)

    this_name =
      Enum.find_value(server_by_name, fn {name, s} -> if s.id == server_id, do: name end)

    case this_name && Enum.find_index(order, &(&1 == this_name)) do
      idx when is_integer(idx) and idx > 0 ->
        order
        |> Enum.take(idx)
        |> Enum.any?(fn name ->
          peer_not_ready?(project_id, Map.get(server_by_name, name), desired, desired_config)
        end)

      _ ->
        false
    end
  end

  defp earlier_server_not_ready?(_intent, _server_id), do: false

  # B-151 #2: hold a `:swap_reap_old` decision when reaping this server's old VM
  # would leave a MULTI-server project with no other server currently serving
  # (:ok). That is exactly the concurrent-swap strand that emptied
  # `be_ops_center` and 503'd ops_center on 2026-06-11; the rolling gate (#1)
  # prevents it by sequencing starts, and this is the backstop that prevents the
  # destructive reap regardless. Single-server projects are EXEMPT (no
  # redundancy to preserve; a momentary swap blip is inherent), so this never
  # deadlocks them. `:await_reap_safe` is a plain observation — it caches, does
  # not actuate, and self-clears the next tick once a peer reports :ok.
  defp apply_reap_guard(%Decision{decision: :swap_reap_old} = decision, project, intent, server_name, server_id) do
    if reap_would_strand?(project, intent, server_name, server_id) do
      %{
        decision
        | decision: :await_reap_safe,
          reason: "holding reap — no other replica is serving"
      }
    else
      decision
    end
  end

  defp apply_reap_guard(decision, _project, _intent, _server_name, _server_id), do: decision

  # B-359: HAProxy-swing gate. Before swinging THIS host's backend slot to its
  # freshly-started VM (`:swap_wait_haproxy` runs `haproxy_converge`, which points
  # `be_<slug>/s<N>` at the new IP), require that a PEER is actually UP in HAProxy.
  # The existing rolling/reap gates judge "serving" by the guest heartbeat
  # (`health == :ok`), but on 2026-06-22 a compute host's heartbeat read `:ok` while its
  # HAProxy backend was Layer4-down — so a compute host swung to its own not-yet-serving
  # new VM with no live peer → both edges 0 backends → exampleapp spinner. Holding
  # at `:swap_wait_haproxy` keeps the OLD VM in rotation until a peer is
  # HAProxy-UP. Fails OPEN (`:unknown` → proceed) so an RPC blip never deadlocks a
  # deploy; single-replica projects are exempt (no peer to protect).
  defp apply_swing_gate(%Decision{decision: :swap_wait_haproxy} = decision, project, intent, server_name, server_id) do
    case peer_serving_status(project, intent, server_name, server_id) do
      :no ->
        %{
          decision
          | decision: :await_peer_serving,
            reason: "holding HAProxy swing — no peer UP in HAProxy; keeping old VM in rotation (B-359)"
        }

      _yes_or_unknown ->
        decision
    end
  end

  defp apply_swing_gate(decision, _project, _intent, _server_name, _server_id), do: decision

  # :yes (a peer label is UP) | :no (multi-replica but no peer UP) | :unknown
  # (single-replica exempt, or HAProxy unreadable → fail open).
  defp peer_serving_status(project, %{replica_servers: order}, server_name, _server_id)
       when is_list(order) and length(order) > 1 do
    case haproxy_up_labels(project, server_name) do
      :unknown ->
        :unknown

      up ->
        peers_up = up |> MapSet.delete(server_label(server_name)) |> MapSet.size()
        if peers_up > 0, do: :yes, else: :no
    end
  end

  defp peer_serving_status(_project, _intent, _server_name, _server_id), do: :unknown

  # HAProxy truth: the MapSet of UP server labels in `be_<slug>` from this host's
  # HAProxy runtime, or `:unknown` on any failure (caller fails open). Only hit on
  # the rare swing/reap gate paths, so the RPC is not on the healthy hot path.
  # `:reconciler_haproxy_up_override` (a `%{slug => [label] | :unknown}` map) short-
  # circuits the RPC — a test seam + ops escape hatch, nil in prod.
  defp haproxy_up_labels(%{slug: slug} = _project, server_name) when is_binary(slug) do
    case Application.get_env(:ops_center, :reconciler_haproxy_up_override) do
      nil ->
        haproxy_up_labels_rpc(slug, server_name)

      overrides when is_map(overrides) ->
        case Map.get(overrides, slug, :unknown) do
          labels when is_list(labels) -> MapSet.new(labels)
          _ -> :unknown
        end
    end
  end

  defp haproxy_up_labels(_project, _server_name), do: :unknown

  defp haproxy_up_labels_rpc(slug, server_name) do
    case Map.get(server_by_name(), server_name) do
      nil ->
        :unknown

      server ->
        case FuseboxActuator.haproxy_up_servers(slug, server) do
          {:ok, labels} -> MapSet.new(labels)
          _ -> :unknown
        end
    end
  end

  defp server_label(server_name) do
    case Topology.index(server_name) do
      n when is_integer(n) -> "s#{n}"
      _ -> nil
    end
  end

  defp reap_would_strand?(project, %{replica_servers: order, project_id: project_id}, server_name, server_id)
       when is_list(order) and length(order) > 1 do
    # B-359: a peer counts as serving only if heartbeat-:ok AND actually UP in
    # HAProxy (fail open if HAProxy is unreadable — fall back to heartbeat). This
    # is the backstop behind the swing gate: even if a peer's HAProxy backend went
    # down after this swap began, we won't reap the last truly-serving VM.
    up = haproxy_up_labels(project, server_name)

    server_by_name()
    |> Map.values()
    |> Enum.filter(&(&1.name in order and &1.id != server_id))
    |> Enum.all?(fn s -> not peer_serving?(project_id, s, up) end)
  end

  defp reap_would_strand?(_project, _intent, _server_name, _server_id), do: false

  # B-359 / B-410: a host counts as SERVING the project iff it has a healthy
  # replica AND (for an HTTP project) its label is UP in `be_<slug>`. Only
  # HTTP-serving placements get a HAProxy backend, so the HAProxy AND is what
  # distinguishes a co-located web (serving) from an ingest (not) on one host.
  # Fails OPEN on `:unknown` (HAProxy unreadable, or an http-less project with no
  # backend) → health-only, so a read blip never deadlocks a gate and http-less
  # projects keep converging on heartbeat truth. Shared by the reap, app-dead,
  # and unplace serving checks so they judge "serving" identically.
  defp peer_serving?(project_id, server, up) do
    server_has_ok_replica?(project_id, server.id) and haproxy_up_ok?(up, server.name)
  end

  defp haproxy_up_ok?(:unknown, _server_name), do: true
  defp haproxy_up_ok?(up, server_name), do: MapSet.member?(up, server_label(server_name))

  # B-337: peer-protection for the app-dead recreate. Unlike the reap guard,
  # stopping an app-dead VM strands nothing (it isn't serving), so the only goal
  # is to avoid recreating EVERY replica of a project in the same tick. A
  # multi-replica project recreates immediately when a peer is serving (:ok);
  # when no peer is serving (all dead) only the earliest-ordered replica
  # recreates and the rest hold as :await_app_recovery — they self-clear the
  # next tick once the earlier one comes back. Single-server projects are exempt
  # (nothing to serialize; recreating the only dead replica is the way back).
  defp apply_app_dead_guard(%Decision{decision: d} = decision, project, intent, server_name, server_id)
       when d in [:recreate_app_dead, :recreate_app_verdict] do
    if app_dead_recreate_blocked?(project, intent, server_name, server_id) do
      # B-610: verdict-driven recreate is peer-protected identically to app-dead
      # recreate — never tear down the last serving replica; serialize one at a time.
      %{
        decision
        | decision: :await_app_recovery,
          reason: "holding #{d} — no peer serving and an earlier replica is still recovering"
      }
    else
      decision
    end
  end

  defp apply_app_dead_guard(decision, _project, _intent, _server_name, _server_id), do: decision

  defp app_dead_recreate_blocked?(
         project,
         %{replica_servers: order, project_id: project_id} = intent,
         server_name,
         server_id
       )
       when is_list(order) and length(order) > 1 do
    # B-410: HTTP-aware serving — a peer counts only if it has a healthy replica
    # AND is UP in HAProxy (so a co-located ingest-only peer doesn't read as
    # "serving" and let us recreate a dead web with no real peer up). Fail-open
    # for http-less projects (heartbeat truth).
    up = haproxy_up_labels(project, server_name)

    peer_serving? =
      server_by_name()
      |> Map.values()
      |> Enum.filter(&(&1.name in order and &1.id != server_id))
      |> Enum.any?(&peer_serving?(project_id, &1, up))

    # A peer is serving → safe to recreate now. Otherwise serialize: defer to
    # the rolling order so only the earliest-ordered dead replica goes first.
    not peer_serving? and earlier_server_not_ready?(intent, server_id)
  end

  defp app_dead_recreate_blocked?(_project, _intent, _server_name, _server_id), do: false

  # ---------------------------------------------------------------------------
  # B-978 — "the app is dead" vs "I cannot hear the app"
  # ---------------------------------------------------------------------------
  #
  # `:recreate_app_dead` reads an absent in-VM heartbeat as a dead app. That is
  # only sound when the channel the heartbeat travels on is intact. It is not:
  # fusebox's `TelemetryForwarder` and the guest `HeartbeatSender` both POST to
  # `ops-center.example.org` **through the posting host's own HAProxy**, i.e. through
  # that host's `be_ops_center` backend. Kill that one backend and every
  # application on the host goes silent at once — and the control plane reads
  # silence as death.
  #
  # That is exactly what happened three times:
  #
  #   * 2026-06-25 — deriver reload churn emptied the edge; exampleapp web looped.
  #   * 2026-06-29 — same churn from a co-located peer deploy; ops_center/a compute host
  #     recreated itself for ~8 min. Hardening item #2 was written then, verbatim,
  #     and never implemented.
  #   * 2026-08-07 — `swap_wait_haproxy` certified a converge it never performed,
  #     the reaper trusted it, and a compute host's `be_ops_center` pointed at a dead
  #     address for 17 minutes. ALL SIX projects on the host were stopped in 20
  #     seconds; coding_agent (a compute host-only) was recreated four times and was
  #     genuinely down ~4 min. Every one of those apps was healthy.
  #
  # The loop is self-sustaining by construction: each recreate boots a VM that
  # posts its heartbeat through the same dead edge, so it still looks dead. It
  # ended only when the unrelated edge fault was independently repaired.
  #
  # So: when the reporting channel is down, the verdict is `:unknown`, not
  # `:dead`, and manifest §1.6 (visibility before action) forbids actuating on
  # `:unknown`. `:await_reporting_path` is that third state. It self-clears on the
  # next tick once the edge has a healthy backend.
  #
  # ## Why the CONTROL-PLANE edge and not the project's own edge
  #
  # The obvious phrasing — "hold while the project's own `be_<slug>` has zero
  # healthy backends" — is wrong, and dangerously so. A genuinely dead app is
  # PRECISELY what drives its own backend to zero. Gating on it would disable the
  # self-heal exactly when it is most needed: a single-replica project (coding_agent
  # is a compute host-only) could never be recreated again, and a project whose replicas
  # are all genuinely dead — a total outage — would be held off permanently. That
  # would re-create the 2026-07-09 shape (ingest/build/parse dead ~90 min because
  # nothing recreated them).
  #
  # `be_ops_center` on the host is the correct signal because it is the REPORTING
  # path, and it is independent of the app being judged: blog dying does not empty
  # `be_ops_center`, but a dead a compute host edge does. It also has a healthy
  # cross-host `server s4` line, so it only reaches zero when the edge itself is
  # broken — never merely because one VM died. For ops_center itself the two
  # backends coincide, which is the one case where the original phrasing was right.
  #
  # ## `{:ok, []}` holds; `:unknown` does NOT
  #
  # The tempting choice is to hold on `:unknown` too ("fail closed"). It is wrong
  # here, and checking production is what showed it: **a build host and a build host run no
  # HAProxy at all** (`show stat` → `socket_connect_failed, :enoent`), so this
  # read is permanently `:unknown` on them. Holding would have silently disabled
  # app-dead recovery forever on the host that runs example_app build + parse —
  # re-creating the 2026-07-09 incident (indexers dead ~90 min because nothing
  # recreated them) in exchange for fixing 2026-08-07. A host with no local
  # HAProxy also has no local edge to post through, so the coupling this gate
  # exists to break is not even present there.
  #
  # So the two cases are genuinely different and are treated differently:
  #
  #   * `{:ok, []}` — HAProxy is running and answered, and the backend has no UP
  #     server. This is the incident signature exactly (a compute host, 2026-08-07: the
  #     socket was readable and fusebox was RPC-reachable throughout). HOLD.
  #   * `:unknown` — socket unreadable / node unreachable / no HAProxy on the
  #     host. We cannot judge, and on two production hosts we never will. Fail
  #     OPEN, exactly as `haproxy_up_ok?/2` and every other B-359 HAProxy-truth
  #     gate in this module already does for the same signal. The per-host
  #     circuit breaker below is the backstop for these hosts — it depends on no
  #     HAProxy read at all, so it bounds several hosts too.
  #
  # A permanent hold is not silent either way: `Monitoring.Rules.RecreateSuppressed`
  # alerts on a sustained one, and there is a kill switch
  # (`config :ops_center, :recreate_reporting_path_gate, false`).
  defp apply_reporting_path_gate(%Decision{decision: d} = decision, server_name)
       when d in [:recreate_app_dead, :recreate_app_verdict] do
    if reporting_path_gate_enabled?() and not reporting_path_healthy?(server_name) do
      Logger.warning(
        "Reconciler.Loop: holding #{d} on #{server_name} — the control-plane reporting edge " <>
          "(be_#{control_plane_slug()}) has no healthy backend there, so an absent heartbeat is " <>
          ":unknown, not :dead (B-978)"
      )

      %{
        decision
        | decision: :await_reporting_path,
          reason:
            "holding #{d} — this host's control-plane edge (be_#{control_plane_slug()}) has zero " <>
              "healthy backends, so its apps cannot register a heartbeat. Absent heartbeat is " <>
              ":unknown, not :dead (B-978, manifest §1.6)"
      }
    else
      decision
    end
  end

  defp apply_reporting_path_gate(decision, _server_name), do: decision

  # HAProxy truth for the host's control-plane backend. Only a POSITIVE read of
  # "running HAProxy, zero UP servers" counts as down; `:unknown` reads as healthy
  # (fails open — see above; hosts with no HAProxy are permanently `:unknown`).
  # Reuses the B-359 read, so the `:reconciler_haproxy_up_override` test seam
  # covers this gate too.
  defp reporting_path_healthy?(server_name) do
    case haproxy_up_labels(%{slug: control_plane_slug()}, server_name) do
      :unknown -> true
      up -> MapSet.size(up) > 0
    end
  end

  # The project whose backend carries every host's reporting channel. Configurable
  # only so a differently-named control plane (or a test fixture) can point it
  # elsewhere; there is no reason to change it in production.
  defp control_plane_slug, do: Application.get_env(:ops_center, :control_plane_slug, "ops_center")

  defp reporting_path_gate_enabled?, do: Application.get_env(:ops_center, :recreate_reporting_path_gate, true)

  # ---------------------------------------------------------------------------
  # B-978 defence in depth — per-host recreate circuit breaker
  # ---------------------------------------------------------------------------
  #
  # Six projects recreated on one host in 30 seconds must be structurally
  # impossible, independent of WHY the control plane believed they were dead. The
  # three occurrences had three different triggers (a migrate hang, a peer
  # deploy's reload churn, a lying swap gate); this bound would have contained all
  # three.
  #
  # Nothing existing constrains it. `invoke_actuator/2`'s actuation lease
  # (B-5299; an advisory lock before) is keyed per (project, server, placement), so it
  # serialises ONE placement's dispatches and says nothing about a fan-out across
  # six different projects on one host — it is not a rate limit and was never
  # intended as one. The B-731 failure backoff is per-key too, and only engages on
  # repeated identical FAILURES; the 2026-08-07 recreates all reported
  # `outcome=ok`.
  #
  # A real app-death event is a per-project accident. Several on one host inside
  # ten minutes is a host-level story, and a host-level story is a page, not an
  # actuation (manifest §1.5 — self-healing must not amplify). So: count actuated
  # recreates on the host in the window; at the cap, hold as
  # `:await_recreate_breaker`, which `Monitoring.Rules.RecreateSuppressed` turns
  # into an alert. The window rolls, so the breaker re-closes on its own once the
  # burst ages out — it never permanently stops convergence.
  #
  # Counted from `reconciler_decisions` (not process state) on purpose: the Loop
  # ran on EVERY ops_center node with no leader election until B-3256, so an
  # in-memory counter was per-node and missed a fan-out split across nodes —
  # which is precisely what the 2026-08-07 log shows (paired dispatch lines from
  # 10.10.1.172 and 10.10.1.217). Now only the Oban peer leader evaluates
  # (`actuating_node?/0`), but leadership moves on a handover, so the table is
  # still the only view that survives one.
  #
  # Shadow rows never count (`actuator_outcome` `:not_attempted`) — a decision that
  # stopped nothing is not part of a storm.
  @recreate_breaker_window_seconds 600
  @recreate_breaker_max 3

  defp apply_recreate_breaker(%Decision{decision: d} = decision, server_id, server_name)
       when d in [:recreate_app_dead, :recreate_app_verdict] do
    if recreate_breaker_enabled?() do
      cap = recreate_breaker_max()

      case recent_host_recreates(server_id) do
        {:ok, n} when n < cap ->
          decision

        {:ok, n} ->
          Logger.error(
            "Reconciler.Loop: recreate circuit breaker OPEN on #{server_name} — #{n} recreates " <>
              "in the last #{recreate_breaker_window_seconds()}s (cap #{cap}). " <>
              "Holding #{d}; this is a host-level fault, not #{n} independent app deaths (B-978)"
          )

          %{
            decision
            | decision: :await_recreate_breaker,
              reason:
                "holding #{d} — #{n} recreates already dispatched on #{server_name} in the last " <>
                  "#{recreate_breaker_window_seconds()}s (cap #{cap}). A host-level " <>
                  "fault, not #{n} independent app deaths — needs an operator, not another stop (B-978)"
          }

        :error ->
          # Cannot count → cannot establish that acting is bounded. §1.6.
          %{
            decision
            | decision: :await_recreate_breaker,
              reason: "holding #{d} — the recreate breaker could not read its own history (B-978)"
          }
      end
    else
      decision
    end
  end

  defp apply_recreate_breaker(decision, _server_id, _server_name), do: decision

  # Actuated recreates recorded against this host inside the window. Crash-proof
  # (the Loop must never die on a transient DB error — manifest §1.5); a failed
  # count returns `:error` and the caller holds.
  defp recent_host_recreates(server_id) when is_binary(server_id) do
    cutoff = DateTime.shift(DateTime.utc_now(), second: -recreate_breaker_window_seconds())

    query =
      ReconcilerDecision
      |> Ash.Query.new()
      |> Ash.Query.filter(
        server_id == ^server_id and
          decision in [:recreate_app_dead, :recreate_app_verdict] and
          actuator_outcome in [:ok, :failed] and
          inserted_at > ^cutoff
      )

    case Ash.count(query, authorize?: false) do
      {:ok, n} when is_integer(n) -> {:ok, n}
      _ -> :error
    end
  rescue
    err ->
      Logger.warning("Reconciler.Loop: recreate breaker count failed: #{Exception.message(err)}")
      :error
  catch
    kind, reason ->
      Logger.warning("Reconciler.Loop: recreate breaker count #{kind}ed: #{inspect(reason)}")
      :error
  end

  defp recent_host_recreates(_server_id), do: :error

  defp recreate_breaker_enabled?, do: Application.get_env(:ops_center, :recreate_breaker, true)

  defp recreate_breaker_window_seconds,
    do: Application.get_env(:ops_center, :recreate_breaker_window_seconds, @recreate_breaker_window_seconds)

  defp recreate_breaker_max, do: Application.get_env(:ops_center, :recreate_breaker_max, @recreate_breaker_max)

  # B-396 (manifest §1.7 / §5.1 #32c): hold an `:unplace` decision unless tearing
  # down this off-desired-set replica is safe — i.e. a server still IN the desired
  # set (replica_servers ∪ composition servers, step d) already has a serving
  # (:ok) replica, OR the desired set is empty (the operator emptied both → an
  # explicit full decommission, where taking the last VM down is the goal).
  # Otherwise hold as `:await_unplace_safe` so the project keeps serving from this
  # VM until a desired-set replica comes up. A peer that is itself being removed
  # does NOT count (it is not in the desired set), so concurrent removals can't
  # strand. Using the UNION (not just replica_servers) is what keeps a
  # composition-managed project (empty replica_servers) from being wrongly read
  # as decommissioned while its composition peers still serve.
  defp apply_unplace_guard(
         %Decision{decision: :unplace} = decision,
         %{replica_servers: rs, project_id: project_id},
         project,
         server_name
       )
       when is_list(rs) do
    order = rs ++ composition_servers(project)

    cond do
      order == [] ->
        decision

      desired_server_serving?(project, project_id, order, server_name) ->
        decision

      true ->
        %{
          decision
          | decision: :await_unplace_safe,
            reason: "holding unplace — no desired-set replica is serving yet"
        }
    end
  end

  defp apply_unplace_guard(decision, _intent, _project, _server_name), do: decision

  defp composition_servers(%{} = project), do: Composition.servers(project)
  defp composition_servers(_), do: []

  # B-410: HTTP-aware — a desired-set server counts as serving only if healthy
  # AND UP in HAProxy, so we never tear down an off-set replica believing a
  # co-located ingest-only peer is serving the project. Fail-open for http-less.
  defp desired_server_serving?(project, project_id, order, server_name) do
    # A project with no HTTP backend (`:heartbeat` health) is never UP in HAProxy,
    # so the HTTP half of the check can only ever say "not serving". The same
    # exemption `unplace_drained?/2` already makes. Without it build_agent's
    # a build host replica held `:await_unplace_safe` from 2026-10-10 on, with its one
    # desired replica (a build host) healthy the whole time.
    up = if http_less?(project), do: :unknown, else: haproxy_up_labels(project, server_name)

    server_by_name()
    |> Map.values()
    |> Enum.filter(&(&1.name in order))
    |> Enum.any?(&peer_serving?(project_id, &1, up))
  end

  # B-396 step 2b: hold :unplace as :unplace_drain until the off-set server's
  # HAProxy backend has actually drained, so we stop the VM only after HAProxy
  # stops routing to it (drain → stop). Reuses the B-359 HAProxy-truth read.
  defp apply_unplace_drain_gate(%Decision{decision: :unplace} = decision, project, server_name) do
    if unplace_drained?(project, server_name) do
      decision
    else
      %{
        decision
        | decision: :unplace_drain,
          reason: "draining — #{server_name} still UP in HAProxy; waiting for deregistration before stop"
      }
    end
  end

  defp apply_unplace_drain_gate(decision, _project, _server_name), do: decision

  # Drained when this server's label is NOT in be_<slug>'s UP set — the deriver
  # deregistered it on the replica_servers change and HAProxy drained it. A
  # project with no HTTP backend (`:heartbeat` health) has nothing to drain →
  # proceed immediately. Fail OPEN on :unknown (HAProxy unreadable): the real
  # drain is the deriver's deregistration on the replica_servers change; this
  # HAProxy-truth read only CONFIRMS it, so a read blip should not deadlock the
  # removal (same fail-open posture as the B-359 swing/reap gate). Safety still
  # holds — the unplace guard already requires a desired-set peer to be serving,
  # and the stop itself is operator-flag-gated.
  defp unplace_drained?(%{health_check_strategy: s}, _server_name) when s in [:heartbeat, "heartbeat"], do: true

  defp unplace_drained?(project, server_name) do
    case haproxy_up_labels(project, server_name) do
      :unknown -> true
      up -> not MapSet.member?(up, server_label(server_name))
    end
  end

  # No HTTP backend: never UP in HAProxy by construction.
  defp http_less?(%{health_check_strategy: s}), do: s in [:heartbeat, "heartbeat"]
  defp http_less?(_), do: false

  defp peer_not_ready?(_project_id, nil, _desired, _desired_config), do: false

  defp peer_not_ready?(project_id, %{id: server_id}, desired, desired_config) do
    case fetch_replica(project_id, server_id, "default") do
      nil ->
        # No replica seeded yet on the earlier peer. Treat as ready so a
        # brand-new project's first bring-up isn't deadlocked — nothing is
        # serving yet, so there's no serving continuity to protect and no
        # 503 to cause by letting this server place in parallel.
        false

      replica ->
        # B-410: the rolling-serialization peer is the "default" (web) placement,
        # matching the fetch_replica("default") above.
        open_swap = fetch_open_swap_attempt(project_id, server_id, "default")
        mid_swap? = open_swap != nil and open_swap.phase not in [:idle, nil]

        # B-229 #2 — strict cross-host serialization. The earlier-ordered peer
        # counts as "ready" (so THIS server may start its swap) only when it has
        # fully converged to the CURRENT desired_version: healthy, no swap in
        # flight, AND already observed on the target hash. A peer that is merely
        # idle+healthy but still on the OLD version (observed != desired) is NOT
        # ready — letting this server start now would put BOTH replicas mid-swap
        # in the same window, the exact concurrent-swap overlap that empties a
        # backend on both HAProxy edges (2026-06-11 ops_center self-deploy;
        # 2026-06-21 example_app app.example.com 503). Holding here serializes the
        # rollout so exactly one replica swaps at a time and the peer keeps
        # serving (old or new) for the whole window. `desired` may be nil very
        # early (pre-promotion); fall back to the liveness-only check then.
        version_behind? = is_binary(desired) and replica.observed_version != desired

        # B-988: the same argument applies verbatim to CONFIG, and until now it
        # was not made. `:apply_config` has been in `@gateable_decisions` all
        # along, but this predicate only ever compared VERSION — so on a pure
        # config change (no new artifact) every replica is already on the desired
        # version, `version_behind?` is false for all of them, the gate never
        # fires, and BOTH replicas restart at once.
        #
        # `apply_config` is not a lightweight edit: fusebox writes the env file
        # and RESTARTS the VM. Two replicas restarting inside one health-check
        # window is exactly the empty-backend condition this gate exists to
        # prevent, arrived at through the config door instead of the version one.
        #
        # Observed 2026-08-07: a config change rippled to example_app and
        # `apply_config` completed on a compute host/default at 18:39:58 and
        # a compute host/default at 18:40:14 — 16 s apart, both restarting — while
        # app.example.com served 503 from 18:39:35 to 18:39:55. B-229 says a deploy
        # must never 503.
        #
        # Nil-safe in the same shape as `desired`: `desired_config_hash` is nil
        # until SyncIntent's first computation, and gating on an unknown target
        # would deadlock a project that has never had one.
        config_behind? =
          is_binary(desired_config) and replica.observed_config_hash != desired_config

        mid_swap? or replica.health != :ok or version_behind? or config_behind? or
          apply_unconfirmed?(replica, DateTime.utc_now())
    end
  end

  # B-1615: `config_behind?` alone cannot hold the gate through an apply_config,
  # because `observed_config_hash` is the CONFIG_HASH the fusebox pump reads from
  # the HOST env file — and apply_config writes that file FIRST, then restarts
  # the guest. Within seconds the peer reports the new hash while its app is
  # still down, and `health` is still :ok from the pump. On 2026-09-27 that let
  # a compute host's apply_config fire 4 s after a compute host's: both ops_center replicas
  # restarted together, ~30 s of control-plane 503 (the same 16 s double
  # restart B-988 was written for on 2026-08-07 — its fix never held).
  #
  # So a peer that applied recently is ready only once its IN-VM app has
  # heartbeated at least @app_restart_margin_s after the attempt — the one clock
  # the pump never writes (B-284). Projects with no in-VM heartbeat at all
  # (`app_last_heartbeat_at` nil: bare metal, pre-ops_center_runtime guests) are not
  # judged by it, and after @apply_confirm_window_s the gate degrades to the old
  # behaviour rather than hold a deploy forever on a silenced app heartbeat
  # (B-982: one dead host HAProxy silences every guest's heartbeat at once).
  @app_restart_margin_s 15
  @apply_confirm_window_s 300

  @doc false
  def apply_unconfirmed?(replica, now) do
    case {Map.get(replica, :last_apply_attempted_at), Map.get(replica, :app_last_heartbeat_at)} do
      {%DateTime{} = attempt, %DateTime{} = app_hb} ->
        DateTime.diff(now, attempt) < @apply_confirm_window_s and
          DateTime.diff(app_hb, attempt) < @app_restart_margin_s

      _ ->
        false
    end
  end

  defp server_by_name do
    case safe_read(Server) do
      {:ok, servers} -> Map.new(servers, &{&1.name, &1})
      _ -> %{}
    end
  end

  @command_decisions [
    :apply_version,
    :apply_config,
    :swap_start_new,
    :swap_health_check_new,
    :swap_wait_haproxy,
    :swap_reap_old,
    :swap_rollback,
    # B-337: recreate (stop) a kernel-up-but-app-dead VM. Must keep firing until
    # the dead VM is actually stopped, so it belongs with the command decisions,
    # not the cached state observations.
    :recreate_app_dead,
    # B-610: verdict-driven recreate — like :recreate_app_dead, must keep firing
    # until the wedged VM is stopped; never cached as converged.
    :recreate_app_verdict
  ]

  defp evaluate_pair(state, project_id, server_id, placement_name, opts) do
    # B-3256: only the leader evaluates (and therefore actuates). See actuating_node?/0.
    if actuating_node?() do
      leader_evaluate_pair(state, project_id, server_id, placement_name, opts)
    else
      state
    end
  end

  @doc """
  B-3256: is THIS node the one that evaluates and actuates?

  The Loop runs on every ops_center node. With every node evaluating, both
  saw the same replica snapshot and dispatched the same decision, one after
  the other or overlapping: on 2026-11-29 both nodes ran `swap_start_new`,
  `swap_health_check_new` and pre-flight for the same example_app placements,
  finishing ~0.3 s apart. The per-placement advisory lock serialises the
  actuations; it cannot make the second one stale-proof, because the winner
  records its phase advance AFTER releasing the lock (SwapBook, B-111). So
  dispatch twice was the steady state, absorbed only because Fusebox
  start/health primitives happen to be idempotent — and it broke the one
  that is not (capability-grant seat issuance raised on the unique seat).

  One evaluator removes the second dispatch at the source. Leadership follows
  the Oban `Global` peer (`LeaderElection.leader?/0`), the same election as
  `MonitoringTick` and the convergers, so no new dependency. It fails CLOSED:
  no reachable peer, no actuation — the advisory lock stays as the backstop
  for the brief overlap of a leadership handover.

  `config :ops_center, :reconciler_leader_only, false` evaluates on every
  node (the pre-B-3256 behaviour; tests). `:reconciler_leader_check` (a
  0-arity fun) overrides the check for the gate's own tests.
  """
  def actuating_node? do
    case Application.get_env(:ops_center, :reconciler_leader_check) do
      fun when is_function(fun, 0) ->
        fun.()

      _ ->
        if Application.get_env(:ops_center, :reconciler_leader_only, true),
          do: OpsCenter.Monitoring.LeaderElection.leader?(),
          else: true
    end
  end

  defp leader_evaluate_pair(state, project_id, server_id, placement_name, opts) do
    # B-410: the evaluation unit is per-placement `(project, server, name)`, so
    # two co-located same-slug VMs on one host (example_app web + ingest on
    # a compute host) cache, rate-limit, and debounce independently. Byte-identical for
    # single-placement projects: every replica carries placement_name "default".
    key = {project_id, server_id, placement_name}
    rate_limit? = Keyword.get(opts, :rate_limit?, false)

    if rate_limit? do
      case Map.get(state.last_evaluated_at, key) do
        %DateTime{} = last_eval ->
          elapsed_ms = DateTime.diff(DateTime.utc_now(), last_eval, :millisecond)

          if elapsed_ms < @min_eval_interval_ms do
            state
          else
            do_evaluate_pair(state, project_id, server_id, placement_name, key)
          end

        nil ->
          do_evaluate_pair(state, project_id, server_id, placement_name, key)
      end
    else
      do_evaluate_pair(state, project_id, server_id, placement_name, key)
    end
  end

  defp do_evaluate_pair(state, project_id, server_id, placement_name, key) do
    state = %{
      state
      | last_evaluated_at: Map.put(state.last_evaluated_at, key, DateTime.utc_now())
    }

    raw_intent = fetch_intent(project_id)
    replica = fetch_replica(project_id, server_id, placement_name)
    project = fetch_project(project_id)
    # B-012: the open SwapAttempt row (or nil) — single source of truth
    # for phase/target_version/last_phase_at/error once the writer side
    # cuts over. Nil today for projects that haven't started any swap
    # in this transition window; the decider falls back to
    # replica.swap_* in that case.
    swap_attempt = fetch_open_swap_attempt(project_id, server_id, placement_name)

    # 2026-06-24 (example_app_build OOM trap): a VM that dies mid-swap — e.g. an
    # OOM on a `drain_when_idle` indexer that is never idle, so its swap sits in
    # `:swap_drain` indefinitely — leaves an open SwapAttempt the evaluator would
    # otherwise continue FOREVER. The in-flight-swap branch wins before the `:down`
    # self-heal, target==desired makes it not `intent_stale?`, and the B-050 reap
    # guard in `maybe_clear_swap_residuals` PRESERVES it "for swap_reap_old" — so a
    # recoverable crash becomes a hard-down needing a manual `end_open_attempt`.
    # When the replica is `:down` with a stale heartbeat the VM is gone (nothing to
    # drain or reap), so abandon the attempt here and let `evaluate` fall through to
    # the cold/`:down` recreate path. Same threshold as the evaluator's
    # `heartbeat_stale?` (@stale_heartbeat_seconds) so abandon + recreate align.
    swap_attempt =
      maybe_abandon_dead_vm_swap(swap_attempt, replica, project_id, server_id, placement_name)

    # B-172: resolve the name from the Server row when there's no replica
    # (cold-start pairs have none) — the cold-start placement gate checks
    # `server_name in intent.replica_servers` and must fail closed only
    # for genuinely unknown servers, not for every first placement.
    server_name =
      (replica && replica.metadata["server_name"]) || server_name_for(server_id)

    # B-397 fold: THE single overlay point for the placement's effective
    # `health_check_strategy`. A composition runs co-located http-less placements
    # (ingest/build/parse, `:heartbeat`) under one `:http` Project; overlaying
    # here means the decider's app-heartbeat gate, the swap-phase `http_less?`
    # skip, the actuator health check, and `unplace_drained?` all read the
    # PLACEMENT's strategy — from ONE project snapshot threaded into BOTH the
    # decision AND the actuator ctx (build_actuator_ctx reuses this project, it
    # no longer re-fetches). Byte-identical for the "default"/web placement.
    project = Placements.effective_project(project, server_name, placement_name)

    # B-396/B-410: per-placement pin. Overlay THIS placement's Placement
    # desired_version/version_pinned onto the intent so the decider, the
    # artifact lookup, the gates AND the actuator all converge to the
    # placement's OWN pin (ingest/build hold while web rolls) — keyed on
    # placement_name so two co-located placements resolve independently.
    # Byte-identical to `raw_intent` when no placement exists or it mirrors the
    # intent — see Placements.effective_intent/4. Threaded as `intent` from here
    # down so there is one notion of "the desired version for this replica".
    intent = Placements.effective_intent(project, server_name, placement_name, raw_intent)

    artifact =
      intent && intent.desired_version &&
        fetch_artifact(project_id, intent.desired_version)

    # B-122 #4 host-truth gate: for a :down VM-strategy replica only (rare —
    # never RPC on the healthy path), ask the host (fusebox) whether the VM is
    # actually running, so the decider won't treat a stale GUEST heartbeat as
    # "VM missing" and recreate-swap a live VM (the 2026-06-08 build_agent
    # flap). Fail-safe `false`/`nil` → swap as before, preserving self-healing.
    # B-410/B-397: the host-truth check is SLUG-granular (fusebox `vm_running?`
    # matches ANY VM of the slug on the host), so under a materialized composition
    # it can't tell one co-located placement's VM from a sibling's — e.g. a :down
    # `ingest` on a compute host reads "running" because the `web` VM shares the slug
    # there, and the decider then holds `:await_heartbeat` and never recreates
    # ingest. Skip it for materialized projects: the `:down + heartbeat_stale`
    # recreate path already requires watchdog-confirmed :down AND a stale pump
    # clock (the pump keeps `last_heartbeat_at` fresh for a live VM regardless of
    # the app), so the host cross-check adds nothing but the co-location false
    # positive. Non-composed projects (incl. the build_agent sidecar this guard
    # was written for) are unaffected.
    host_vm_running =
      if replica && replica.health == :down && server_name != "" && project &&
           project.deploy_strategy != :bare_metal &&
           not Composition.materialization_enabled?(project) do
        FuseboxActuator.host_vm_running?(%{project: project, server: %{name: server_name}})
      end

    # B-122 #1 reaper exclusion: the single builder VM (persistent sidecar)
    # must not be recreate-swapped out from under an in-flight build just
    # because compile CPU starved its heartbeat. Only checked on the same
    # rare :down path as #4, and only for the sidecar project (build_agent).
    # B-733 widens this beyond the B-122 `:down` path. The reaper exclusion only
    # ever asked "is a build running?" when the replica looked DEAD — so a
    # NORMAL version deploy (replica healthy, desired_version advanced) never
    # consulted it, and the recreate swap stopped the builder mid-compile. That
    # is the 2026-07-26 shape: a truncated sidecar cache plus a
    # `schema_migrations` lock left held by the killed session.
    #
    # Now computed for any sidecar project, so the decider can hold the swap
    # too. One extra read per tick for the single sidecar project (build_agent),
    # and only while it has a replica at all.
    build_in_flight =
      if replica && project && project.sidecar_path not in [nil, ""] do
        build_in_flight?()
      end

    # B-1546: the host-charged CPU rate, read only when the decider needs it (a
    # heartbeat placement whose app clock is already stale past the app-dead
    # threshold). It is how a KILLED app, whose verdict froze at "ok", is told apart
    # from a busy indexer. Nil (too few samples) fails closed.
    app_cpu_cores =
      if replica && Reconciler.needs_app_cpu?(%{project: project, replica: replica}) do
        ReplicaCpu.recent_cores(project_id, server_id, placement_name)
      end

    %Decision{} =
      decision =
      Reconciler.evaluate(%{
        intent: intent,
        replica: replica,
        swap_attempt: swap_attempt,
        artifact: artifact,
        server_name: server_name,
        # B-410/B-397: thread the placement name so the decider's placement gate
        # (`server_in_intent?`) can check the EXACT declared (server, placement)
        # under a materialized composition — a cold pair has no replica to read it
        # from. Defaults to "default" for un-composed projects (byte-identical).
        placement_name: placement_name,
        project: project,
        host_vm_running: host_vm_running,
        build_in_flight: build_in_flight,
        app_cpu_cores: app_cpu_cores,
        apply_retry:
          apply_retry(
            Map.get(state.apply_failures, key),
            intent && intent.desired_config_hash,
            now_ms()
          )
      })

    # B-151: the rolling-deploy gate is computed HERE — inside the single funnel
    # that BOTH the reactive ({:reevaluate}) and periodic (do_reevaluate_all)
    # paths pass through — so no caller can bypass it. Pre-B-151 only
    # do_reevaluate_all passed `gate_swap:`; the reactive path (triggered by a
    # desired_version flip, i.e. every deploy) evaluated ungated, so both
    # replicas of a project could enter :swap_start_new in the same window. That
    # swapped both ops_center VMs at once and emptied `be_ops_center` on both
    # HAProxy edges → the 2026-06-11 self-deploy 503. The `opts[:gate_swap]`
    # carrier is retired; the gate now reads sibling state from the DB directly.
    decision = apply_rolling_gate(decision, earlier_server_not_ready?(intent, server_id))
    # B-359: HAProxy-swing gate — don't swing this host's backend to its new VM
    # if no peer is actually UP in HAProxy (heartbeat-:ok is not enough; the
    # 2026-06-22 exampleapp both-down). Keeps the old VM in rotation until a peer
    # serves. Placed before the reap guard since the swing precedes the reap.
    decision = apply_swing_gate(decision, project, intent, server_name, server_id)
    # B-151 #2: belt-and-suspenders reap guard — never reap the old VM if it
    # would strand a multi-server project with no other server serving (the
    # concurrent-swap failure mode the rolling gate above is meant to prevent).
    # B-359: now HAProxy-truth-aware, not just heartbeat.
    decision = apply_reap_guard(decision, project, intent, server_name, server_id)
    # B-337: peer-protection for the app-dead self-heal. Recreating (stopping) a
    # dead VM can't strand a *serving* one (it serves nothing), but we still
    # serialize recovery: when a multi-replica project has NO peer serving, only
    # the earliest-ordered dead replica recreates this tick; the rest hold as
    # :await_app_recovery so we never stop every replica at once. A peer that IS
    # serving makes this recreate immediately safe. Single-replica is unguarded.
    decision = apply_app_dead_guard(decision, project, intent, server_name, server_id)
    # B-978 (manifest §1.6): the app-dead verdict is only meaningful when the
    # reporting channel is intact. fusebox posts every host's telemetry and
    # heartbeats through that host's own `be_ops_center` backend, so a dead
    # control-plane edge presents as "every app on the host is dead" — the
    # 2026-06-25 / 2026-06-29 / 2026-08-07 loop. Absent heartbeat + broken
    # reporting path = :unknown, and §1.6 forbids actuating on :unknown.
    decision = apply_reporting_path_gate(decision, server_name)
    # B-978 defence in depth: even with a trustworthy signal, N recreates on one
    # host inside the window is a host-level fault, not N independent app deaths.
    # Hold + alert instead of storming (six projects stopped in 20s on 2026-08-07).
    # Placed AFTER the reporting-path gate so the more specific, more actionable
    # reason wins when both apply.
    decision = apply_recreate_breaker(decision, server_id, server_name)
    # B-396 (manifest §1.7 / §5.1 #32c): peer-protection for :unplace. Never tear
    # down a replica that is keeping the project up — hold as :await_unplace_safe
    # until a DESIRED-set server is serving (or the desired set is empty, i.e. an
    # explicit decommission). The drain→stop actuation exists (SwapBook routes
    # :unplace to the placement-scoped stop_vm_for_version, B-512) but only fires
    # when BOTH the global mode and `placement_unplace_mode` are :authoritative
    # (Actuator.unplace_authoritative?/0); until an operator opts in, this guard
    # shapes what /drift shows (visibility before action, §1.6).
    decision = apply_unplace_guard(decision, intent, project, server_name)
    # B-396 step 2b: drain → stop. Hold :unplace as :unplace_drain until the
    # off-set server's HAProxy backend is deregistered/drained (the deriver
    # reacts to the replica_servers change), so in-flight requests finish before
    # the VM is stopped. No-op once the guard already turned it into
    # :await_unplace_safe.
    decision = apply_unplace_drain_gate(decision, project, server_name)

    prev = Map.get(state.last_decision, key)
    cache_entry = cache_entry(decision)

    # `:apply_*` and phased-swap actuator decisions must keep firing
    # until the replica converges, even when the cached decision atom
    # matches. Timer-only phases (:swap_wait_haproxy, :swap_drain) do
    # NOT need this — they advance on wall-clock expiry and re-evaluating
    # them faster than the timer just wastes DB writes. State observations
    # (:converged, :paused, :await_*, :no_intent) still cache so we
    # don't write a new row every tick.
    command_decisions = @command_decisions

    cond do
      prev == cache_entry and decision.decision not in command_decisions ->
        state

      # B-731: a command decision that keeps failing the SAME way is not making
      # progress, and re-dispatching it every tick is actively harmful. Measured
      # over 14 days: 20,603 of 28,021 `swap_start_new` decisions were actuator
      # FAILURES — 6,266 `:enospc`, 5,103 `:timeout`, 4,998 `:artifact_not_present`
      # — 202 hours of retrying conditions a retry cannot fix, and the bulk of a
      # 451k-row / 312 MB `reconciler_decisions` table (which B-107 already had to
      # prune for taxing the Patroni leader).
      #
      # Worse than wasteful: on 2026-07-26 a `{:zfs_create_failed, dataset already
      # exists}` retry loop kept a udev worker pinned on the zvol, so the very
      # cleanup that would have fixed it could not run (B-724). Hammering made the
      # wedge unrecoverable; pausing the project let it clear in 30 s.
      #
      # So: back off. NOT a circuit breaker — convergence must never stop (§1.5).
      # The delay is capped and the counter resets the instant anything changes
      # (different error, different target, or a success), so a transient failure
      # still retries within seconds and only a genuinely stuck one decays to the
      # cap and keeps probing there.
      backoff_active?(state, key, decision) ->
        state

      true ->
        mode = Actuator.mode()

        {actuator_outcome, actuator_error} =
          if mode == :authoritative do
            maybe_actuate(decision, %{
              intent: intent,
              replica: replica,
              artifact: artifact,
              # B-397 fold: carry the SAME (placement-strategy-overlaid) project the
              # decision was computed from, so the actuator ctx reuses one snapshot
              # instead of re-fetching a raw project (single overlay point).
              project: project,
              project_id: project_id,
              server_id: server_id,
              placement_name: placement_name,
              swap_attempt: swap_attempt
            })
          else
            {:not_attempted, nil}
          end

        shadow? = mode != :authoritative

        persist(project_id, server_id, placement_name, decision, %{
          shadow: shadow?,
          actuator_outcome: actuator_outcome,
          actuator_error: actuator_error
        })

        maybe_clear_swap_residuals(decision, project_id, server_id, placement_name)

        Broadcaster.broadcast(:replicas, %{
          event: :reconciler_decision,
          project_id: project_id,
          server_id: server_id,
          placement_name: placement_name,
          decision: decision.decision,
          shadow: shadow?,
          actuator_outcome: actuator_outcome
        })

        state
        |> record_attempt_outcome(key, decision, actuator_outcome, actuator_error)
        |> record_apply_failure(key, decision, actuator_outcome, actuator_error)
        |> Map.update!(:last_decision, &Map.put(&1, key, cache_entry))
    end
  end

  # --- B-731: repeated-identical-failure backoff -------------------------------
  #
  # Delay schedule, doubling from one periodic tick to a 5-minute cap. The cap is
  # the point: a stuck replica keeps being retried forever (self-healing is not
  # negotiable, §1.5) — just at 12/hour instead of ~200/hour.
  @backoff_base_ms 30_000
  @backoff_max_ms 300_000
  # Failures before backoff engages at all, so an ordinary transient blip (one
  # RPC timeout, a peer mid-restart) still retries on the very next tick.
  @backoff_after 3

  # Preconditions where RETRYING IS THE RECOVERY MECHANISM, not a symptom of being
  # stuck. `Actuators.Fusebox.ensure_artifact_present/3` dispatches distribution
  # and deliberately returns `{:error, :distributing}` for that tick — "the deploy
  # proceeds only after present_on is observed at the start of the next
  # evaluation". `:artifact_not_present` is the same shape while the artifact is
  # still being built or copied.
  #
  # These are the two most common "failures" in the fleet (4,998 + 657 of 20,603
  # over 14 days) and they are not failures at all — they are an await. Backing
  # them off at 3 would add up to 30s, then 60s, to a perfectly healthy deploy
  # while a tarball copies, which is the exact opposite of what this backoff is
  # for. Observed doing precisely that after the B-731 deploy: 73 of them on an
  # ops_center rollout that was converging normally.
  #
  # They still back off EVENTUALLY — an artifact that never arrives really is
  # stuck, and deserves the same rate limit as anything else — just with enough
  # headroom for a large tarball to cross the wire first (example_app's release is
  # ~169 MB). At ~30s per periodic tick, 20 attempts is ~10 minutes of grace.
  #
  # The proper fix is to stop calling these failures at all and model them as
  # `:await_*` decisions, which are cached state observations and so do not write
  # a row every tick either. That is a decision-semantics change; this is the
  # contained version.
  @self_resolving_errors [":artifact_not_present", ":distributing"]
  @self_resolving_backoff_after 20

  defp backoff_active?(state, key, %Decision{} = decision) do
    entry = cache_entry(decision)

    case Map.get(state.failures, key) do
      {^entry, err, count, last_ms} ->
        threshold = backoff_after(err)
        count >= threshold and now_ms() - last_ms < backoff_delay(count, threshold)

      _ ->
        false
    end
  end

  # B-5299: an actuator RPC timeout is the most expensive failure there is. The
  # Loop is serial, so each one has already held every other project for the
  # whole RPC budget (up to 300 s): three in a row kept fusebox's rollout waiting
  # behind another project's slow apply_config on 2026-12-23 and 2026-12-24.
  # Back it off after the first, so the next pass serves everyone else first.
  # `rpc_call/5` turns `{:badrpc, :timeout}` into `{:error, :timeout}`, which
  # SwapBook records as exactly ":timeout".
  @timeout_error ":timeout"

  defp backoff_after(err) do
    cond do
      err == @timeout_error -> 1
      self_resolving?(err) -> @self_resolving_backoff_after
      true -> @backoff_after
    end
  end

  defp self_resolving?(err) do
    Enum.any?(@self_resolving_errors, &String.contains?(err, &1))
  end

  defp backoff_delay(count, threshold) do
    min(@backoff_base_ms * 2 ** (count - threshold), @backoff_max_ms)
  end

  # Reset on ANY change — success, a different decision, or a different error.
  # That is what keeps this a backoff rather than a circuit breaker: the moment
  # the situation differs from the one that was failing, full-rate retry resumes.
  defp record_attempt_outcome(state, key, %Decision{} = decision, :failed, error) do
    err = to_string(error || "")
    ce = cache_entry(decision)

    entry =
      case Map.get(state.failures, key) do
        {^ce, ^err, count, _} -> {ce, err, count + 1, now_ms()}
        _ -> {ce, err, 1, now_ms()}
      end

    {_, _, count, _} = entry

    if count == backoff_after(err) do
      Logger.warning(
        "Reconciler: #{decision.decision} failed #{count}x identically — backing off " <>
          "(capped at #{div(@backoff_max_ms, 1000)}s; resets on a new target, a different " <>
          "error, or a success): #{err}",
        project_id: elem(key, 0),
        placement: elem(key, 2)
      )
    end

    %{state | failures: Map.put(state.failures, key, entry)}
  end

  defp record_attempt_outcome(state, key, _decision, _outcome, _error) do
    %{state | failures: Map.delete(state.failures, key)}
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # --- B-8: retry a failed in-place restart soon ---------------------------------
  #
  # A failed `bin/migrate` (or restart) on an in-place apply_config leaves the
  # app stopped: the host stopped the old app before migrate. Nothing heartbeats,
  # so the in-flight gates (Reconciler.apply_config_in_flight?/1, Dispatch's
  # B-2023 guard) would hold the next attempt for their 300 s cap. Three quick
  # retries heal a transient cause (a short DB outage, a lock timeout) within
  # about two minutes; after them the normal cadence resumes, so a real schema
  # error doesn't restart the app every minute. In memory and per node: a peer
  # node's Loop keeps the normal cadence, which is the safe side.
  @apply_retry_delays_ms [15_000, 30_000, 60_000]
  @retryable_apply_errors ["migrate_failed", "restart_failed"]

  @doc false
  @spec retryable_apply_error?(String.t() | nil) :: boolean()
  def retryable_apply_error?(err) when is_binary(err), do: Enum.any?(@retryable_apply_errors, &String.contains?(err, &1))

  def retryable_apply_error?(_), do: false

  @doc false
  # The retry number (2, 3, 4) when one is due now, else nil.
  @spec apply_retry(map() | nil, String.t() | nil, integer()) :: pos_integer() | nil
  def apply_retry(%{config_hash: hash, attempts: n, failed_at_ms: at}, hash, now)
      when n <= length(@apply_retry_delays_ms) do
    if now - at >= Enum.at(@apply_retry_delays_ms, n - 1), do: n + 1
  end

  def apply_retry(_entry, _desired_config_hash, _now), do: nil

  defp record_apply_failure(state, key, %Decision{decision: :apply_config} = d, :failed, error) do
    if retryable_apply_error?(error && to_string(error)) do
      attempts =
        case Map.get(state.apply_failures, key) do
          %{config_hash: h, attempts: n} when h == d.desired_config_hash -> n + 1
          _ -> 1
        end

      entry = %{config_hash: d.desired_config_hash, attempts: attempts, failed_at_ms: now_ms()}
      %{state | apply_failures: Map.put(state.apply_failures, key, entry)}
    else
      state
    end
  end

  defp record_apply_failure(state, key, %Decision{decision: d}, outcome, _error)
       when (d == :apply_config and outcome == :ok) or d == :converged,
       do: %{state | apply_failures: Map.delete(state.apply_failures, key)}

  defp record_apply_failure(state, _key, _decision, _outcome, _error), do: state

  defp cache_entry(%Decision{} = decision) do
    {decision.decision, decision.desired_version, decision.desired_config_hash, decision.swap_phase}
  end

  # Decisions that map directly to an actuator primitive call. The
  # phased swap decisions (:swap_*) each invoke one Fusebox primitive
  # per tick and advance ReplicaState.swap_phase based on the outcome
  # — see `advance_phase_on_outcome/4`. The legacy :apply_version /
  # :apply_config decisions stay as single-shot calls (used today by
  # bare-metal projects + config-only restarts).
  @actuator_actions [
    :apply_version,
    :apply_config,
    :swap_start_new,
    :swap_health_check_new,
    :swap_wait_haproxy,
    :swap_reap_old,
    :swap_rollback
  ]

  defp maybe_actuate(%Decision{decision: action} = decision, ctx_inputs) when action in @actuator_actions do
    case build_actuator_ctx(ctx_inputs, decision) do
      {:ok, ctx} ->
        invoke_actuator(action, ctx)

      {:error, reason} ->
        Logger.warning("Reconciler.Loop: cannot build actuator context for #{action}: #{inspect(reason)}")

        {:failed, "context: #{inspect(reason)}"}
    end
  end

  # B-337/B-654: recreate a kernel-up-but-app-dead VM (stop primitive via SwapBook;
  # the next tick's drift detection starts a fresh VM). B-654 gave it its OWN gate
  # (Actuator.app_dead_recreate_authoritative?/0 — global mode AND app_dead_recreate_
  # mode, default :authoritative so behavior is unchanged) so this destructive stop
  # can be silenced at runtime without a deploy. When disabled, persist the decision
  # (visible on /drift) with a :not_attempted outcome.
  defp maybe_actuate(%Decision{decision: :recreate_app_dead} = decision, ctx_inputs) do
    if Actuator.app_dead_recreate_authoritative?() do
      case build_actuator_ctx(ctx_inputs, decision) do
        {:ok, ctx} ->
          invoke_actuator(:recreate_app_dead, ctx)

        {:error, reason} ->
          Logger.warning("Reconciler.Loop: cannot build actuator context for recreate_app_dead: #{inspect(reason)}")

          {:failed, "context: #{inspect(reason)}"}
      end
    else
      {:not_attempted, "recreate_app_dead shadow (app_dead_recreate_mode != :authoritative)"}
    end
  end

  # B-396 step 2b: the unplace stop (drain already confirmed by the drain gate).
  # Gated by its OWN flag (Actuator.unplace_authoritative?/0 — both the global
  # mode AND placement_unplace_mode must be :authoritative) so removal stays
  # visible-but-inert until an operator opts in. When disabled, persist the
  # decision (visible on /drift) with a :not_attempted outcome.
  defp maybe_actuate(%Decision{decision: :unplace} = decision, ctx_inputs) do
    if Actuator.unplace_authoritative?() do
      case build_actuator_ctx(ctx_inputs, decision) do
        {:ok, ctx} ->
          invoke_actuator(:unplace, ctx)

        {:error, reason} ->
          Logger.warning("Reconciler.Loop: cannot build actuator context for unplace: #{inspect(reason)}")

          {:failed, "context: #{inspect(reason)}"}
      end
    else
      {:not_attempted, "unplace shadow (placement_unplace_mode != :authoritative)"}
    end
  end

  # B-610: the verdict-driven recreate stop (peer-protected upstream by
  # apply_app_dead_guard, identical to :recreate_app_dead). Gated by its OWN flag
  # (Actuator.verdict_recreate_authoritative?/0 — both the global mode AND
  # verdict_recreate_mode must be :authoritative) so it stays visible-but-inert on
  # /drift until an operator opts in (§1.6, mirrors :unplace). In-VM recovery
  # (B-609) is the first line; this is the reconciler backstop.
  defp maybe_actuate(%Decision{decision: :recreate_app_verdict} = decision, ctx_inputs) do
    if Actuator.verdict_recreate_authoritative?() do
      case build_actuator_ctx(ctx_inputs, decision) do
        {:ok, ctx} ->
          invoke_actuator(:recreate_app_verdict, ctx)

        {:error, reason} ->
          Logger.warning("Reconciler.Loop: cannot build actuator context for recreate_app_verdict: #{inspect(reason)}")

          {:failed, "context: #{inspect(reason)}"}
      end
    else
      {:not_attempted, "verdict-recreate shadow (verdict_recreate_mode != :authoritative)"}
    end
  end

  # `:swap_drain` is a pure-timer phase: it advances to :swap_reap_old
  # on wall-clock expiry. The reconciler's evaluate_swap_phase/2 decides
  # when the timer has expired; here we just persist that observation.
  defp maybe_actuate(%Decision{decision: :swap_drain} = decision, ctx_inputs) do
    # If the decision atom MATCHES the current swap_phase column the
    # cool-down hasn't expired yet — no DB write needed beyond the
    # ReconcilerDecision row.
    replica = ctx_inputs.replica
    current_phase = replica && Map.get(replica, :swap_phase, :idle)

    if current_phase == :swap_drain do
      {:not_attempted, nil}
    else
      # Phase column has fallen behind; advance it.
      SwapBook.advance_phase(
        ctx_inputs.project_id,
        ctx_inputs.server_id,
        ctx_inputs.placement_name,
        :swap_drain,
        target_version: decision.swap_target_version || decision.desired_version
      )

      {:ok, nil}
    end
  end

  defp maybe_actuate(_decision, _inputs), do: {:not_attempted, nil}

  # B-1462 steps 1–2: dispatch through the shared Reconciler.Dispatch
  # boundary (verbatim extraction of this module's former
  # invoke_actuator/2 — same placement-scoped fence (a row lease since
  # B-5299), same ensure_attempt_open-before-fence ordering, same
  # catch-everything branches). The fallback worker now contends on the
  # SAME fence instead of dispatching unlocked.
  defp invoke_actuator(action, ctx), do: dispatch_outcome(Dispatch.dispatch(action, ctx, via: "loop"))

  @doc false
  # Any skip, not just the fence: B-2023 added `:apply_in_flight`, and matching
  # only `:advisory_lock_held` crashed the Loop on it (CaseClauseError) on
  # every re-evaluation while the evaluator and Dispatch disagreed about an
  # in-flight apply — a restart loop (2026-10-20).
  def dispatch_outcome({:not_attempted, reason}), do: {:not_attempted, to_string(reason)}
  def dispatch_outcome({:ok, outcome, error_msg}), do: {outcome, error_msg}
  def dispatch_outcome({:failed, msg}), do: {:failed, msg}

  # When a replica reaches `:converged` with leftover swap diagnostics
  # (a previous failed target's hash + error string), clear them. The
  # Ash action is idempotent and only writes when something is actually
  # set, so the no-op case is cheap.
  defp maybe_clear_swap_residuals(%Decision{decision: :converged}, project_id, server_id, placement_name) do
    # B-012: a :converged decision with an open SwapAttempt means a swap
    # finished without going through :swap_reap_old → :idle — it was
    # superseded or otherwise abandoned. End the attempt with :abandoned
    # so the history table is honest.
    #
    # B-694: this used to be keyed off the ReplicaState row (`when not is_nil(replica)`),
    # which silently no-opped for a COLD-START pair — a first placement has an
    # open attempt but NO replica row until the new VM's first heartbeat. A
    # cold-start dispatch that failed (e.g. `:distributing`) therefore left an
    # attempt that could never be abandoned: every later tick decided
    # "abandoning stale swap → :converged" and then did nothing, so the pair was
    # permanently false-converged with no VM and ConvergenceStuck firing forever
    # (example_app/a build host/compute, 2026-07-22). The identifiers are taken from the
    # evaluation ctx instead of the replica, so cold-start pairs clear too.
    #
    # B-050: guard against premature abandonment. When the swap target
    # matches the current intent AND previous_version differs from target
    # (there's a real old VM to reap), don't abandon — let the swap finish
    # through swap_reap_old. Only abandon when:
    # 1. The intent has diverged (target ≠ desired) — genuine B-013 case, or
    # 2. previous_version is nil or equals target — bookkeeping is corrupted,
    #    nothing useful to reap.
    case fetch_open_swap_attempt(project_id, server_id, placement_name || "default") do
      %{target_version: tv, previous_version: pv} = attempt ->
        # B-396 cutover follow-up: this compares the open attempt to the
        # PROJECT-WIDE desired_version, not the per-placement pin. Harmless while
        # placements mirror their intent (the value is identical); once a
        # placement pins its own version this should resolve via
        # Placements.effective_intent/3 (needs server_name) before the cutover.
        intent = fetch_intent(project_id)
        desired = intent && intent.desired_version

        should_abandon? =
          tv != desired or is_nil(pv) or pv == tv

        if should_abandon? do
          Logger.info(
            "swap_attempt :abandoned — target=#{slice(tv)} desired=#{slice(desired)} previous=#{slice(pv)} project_id=#{project_id} server_id=#{server_id} placement=#{placement_name}"
          )

          attempt
          |> Ash.Changeset.for_update(:end_attempt, %{outcome: :abandoned}, authorize?: false)
          |> Ash.update(authorize?: false)
        else
          Logger.info(
            "swap_attempt preserved for swap_reap_old — target=#{slice(tv)} previous=#{slice(pv)} matches desired=#{slice(desired)}"
          )

          :ok
        end

      _ ->
        :ok
    end
  end

  defp maybe_clear_swap_residuals(_, _, _, _), do: :ok

  defp build_actuator_ctx(%{intent: nil}, _), do: {:error, :no_intent}
  defp build_actuator_ctx(%{project: nil}, _), do: {:error, :no_project}

  defp build_actuator_ctx(
         %{
           intent: intent,
           project: project,
           replica: replica,
           artifact: artifact,
           server_id: server_id,
           swap_attempt: swap_attempt
         } = inputs,
         %Decision{} = decision
       ) do
    # B-397 fold: the actuator ctx REUSES the placement-strategy-overlaid project
    # the decision was computed from (threaded via ctx_inputs) rather than
    # re-fetching a raw Project — so `SwapBook.http_less?` and the actuator health
    # check see the SAME `health_check_strategy` the decider did. One overlay
    # point (do_evaluate_pair), one project snapshot for decide + actuate. Server
    # is still resolved fresh (it carries no placement overlay).
    case Ash.get(Server, server_id, authorize?: false) do
      {:ok, server} ->
        {:ok,
         %{
           project: project,
           server: server,
           intent: intent,
           replica: replica,
           artifact: artifact,
           swap_attempt: swap_attempt,
           # B-410: SwapBook keys the open-attempt on placement_name (via pn/1).
           placement_name: Map.get(inputs, :placement_name) || "default",
           decision: decision
         }}

      {:error, _} = err ->
        err
    end
  end

  defp slice(nil), do: "—"
  defp slice(s) when is_binary(s), do: String.slice(s, 0, 12)

  defp fetch_intent(project_id) do
    query = Ash.Query.filter(ProjectIntent, project_id == ^project_id)

    case SafeRead.read_one(query, authorize?: false) do
      {:ok, intent} -> intent
      _ -> nil
    end
  end

  defp fetch_replica(project_id, server_id, placement_name) do
    query =
      Ash.Query.filter(
        ReplicaState,
        project_id == ^project_id and server_id == ^server_id and
          placement_name == ^placement_name
      )

    case SafeRead.read_one(query, authorize?: false) do
      {:ok, replica} -> replica
      _ -> nil
    end
  end

  # B-410: a HOST-level serving check for the cross-host continuity gates
  # (reap / app-dead / unplace) — true when ANY placement on `(project, server)`
  # is heartbeat-:ok, so a host counts as serving the project even after
  # co-location puts >1 same-slug VM on it. Identical to the old single-replica
  # `fetch_replica/2 |> health == :ok` when there is one placement per host.
  defp server_has_ok_replica?(project_id, server_id) do
    query =
      Ash.Query.filter(ReplicaState, project_id == ^project_id and server_id == ^server_id)

    case safe_read(query) do
      {:ok, replicas} -> Enum.any?(replicas, &(&1.health == :ok))
      _ -> false
    end
  end

  # B-012: the open SwapAttempt row for this (project, server, placement), or
  # nil if no swap is in flight. Delegates to SwapBook (B-104), the shared
  # bookkeeping module for both reconciler dispatch paths.
  defp fetch_open_swap_attempt(project_id, server_id, placement_name) do
    SwapBook.fetch_open_swap_attempt(project_id, server_id, placement_name)
  end

  # Mirror of the evaluator's @stale_heartbeat_seconds (reconciler.ex): a
  # replica whose heartbeat lapsed past this is treated as a dead VM.
  @stale_heartbeat_seconds 60

  # 2026-06-24: end an open SwapAttempt whose VM has died mid-swap so the
  # evaluator can self-heal instead of continuing a phantom phase forever. See
  # the call site for the full rationale (the example_app_build OOM hard-down).
  # Conservative: only fires for a `:down` replica with a heartbeat staler than
  # the evaluator's own threshold, so a legitimately-progressing swap (fresh
  # heartbeats) is never interrupted. Returns the (now nil) attempt to thread on.
  defp maybe_abandon_dead_vm_swap(nil, _replica, _project_id, _server_id, _placement_name), do: nil

  defp maybe_abandon_dead_vm_swap(swap_attempt, replica, project_id, server_id, placement_name) do
    if replica && replica.health == :down && heartbeat_dead?(replica) do
      Logger.info(
        "Reconciler.Loop: VM down mid-swap (phase=#{inspect(Map.get(swap_attempt, :phase))}, heartbeat #{stale_seconds(replica)}s stale) — abandoning open SwapAttempt so the :down self-heal recreates it (project_id=#{project_id} server_id=#{server_id} placement=#{placement_name})"
      )

      SwapBook.end_open_attempt(project_id, server_id, placement_name, :abandoned)
      nil
    else
      swap_attempt
    end
  end

  defp heartbeat_dead?(%{last_heartbeat_at: %DateTime{} = ts}),
    do: DateTime.diff(DateTime.utc_now(), ts, :second) > @stale_heartbeat_seconds

  defp heartbeat_dead?(_), do: true

  defp stale_seconds(%{last_heartbeat_at: %DateTime{} = ts}), do: DateTime.diff(DateTime.utc_now(), ts, :second)

  defp stale_seconds(_), do: nil

  defp fetch_artifact(project_id, hash) do
    query = Ash.Query.filter(BuildArtifact, project_id == ^project_id and artifact_hash == ^hash)

    case SafeRead.read_one(query, authorize?: false) do
      {:ok, artifact} -> artifact
      _ -> nil
    end
  end

  defp fetch_project(project_id) do
    case Ash.get(Project, project_id, authorize?: false) do
      {:ok, project} -> project
      _ -> nil
    end
  end

  # B-172: canonical server name for a pair with no ReplicaState yet.
  # Crash-proof like the other fetchers; "" fails the placement gate closed.
  defp server_name_for(server_id) do
    case Ash.get(Server, server_id, authorize?: false) do
      {:ok, %{name: name}} when is_binary(name) -> name
      _ -> ""
    end
  end

  defp persist(project_id, server_id, placement_name, %Decision{} = decision, opts) do
    attrs = %{
      project_id: project_id,
      server_id: server_id,
      placement_name: placement_name,
      decision: decision.decision,
      reason: decision.reason,
      desired_version: decision.desired_version,
      observed_version: decision.observed_version,
      desired_config_hash: decision.desired_config_hash,
      observed_config_hash: decision.observed_config_hash,
      health: decision.health,
      shadow: Map.get(opts, :shadow, true),
      actuator_outcome: Map.get(opts, :actuator_outcome, :not_attempted),
      actuator_error: Map.get(opts, :actuator_error),
      metadata: decision.metadata
    }

    # B-472: the decision row is pure observability — it must NEVER be
    # load-bearing on actuation (which already ran above). Persist fail-soft:
    # a validation error (e.g. a future decision atom not yet in the `one_of`),
    # a DB error, or any unexpected raise/exit degrades to a logged warning and
    # we keep converging. The telemetry heartbeat below still fires either way,
    # so a decision-write outage can't masquerade as a silent reconciler.
    try do
      case ReconcilerDecision
           |> Ash.Changeset.for_create(:record, attrs, authorize?: false)
           |> Ash.create() do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "Reconciler.Loop: failed to persist decision project=#{project_id} server=#{server_id} decision=#{inspect(decision.decision)} reason=#{inspect(reason)}"
          )
      end
    rescue
      e ->
        Logger.warning(
          "Reconciler.Loop: decision persist crashed (swallowed) project=#{project_id} server=#{server_id} decision=#{inspect(decision.decision)} error=#{Exception.message(e)}"
        )
    catch
      kind, reason ->
        Logger.warning(
          "Reconciler.Loop: decision persist threw #{kind} (swallowed) project=#{project_id} server=#{server_id} decision=#{inspect(decision.decision)} reason=#{inspect(reason)}"
        )
    end

    :telemetry.execute(
      [:ops_center, :reconciler, :decided],
      %{},
      %{
        source: :loop,
        project_id: project_id,
        server_id: server_id,
        decision: decision.decision,
        swap_phase: decision.swap_phase
      }
    )
  end
end
