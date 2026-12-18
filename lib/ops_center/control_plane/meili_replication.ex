defmodule OpsCenter.ControlPlane.MeiliReplication do
  @moduledoc """
  Driver for the sharded Meilisearch build→serve cadence (B-267 epic).

  The fusebox primitives (`Fusebox.ControlPlane.meili_{snapshot,send,gc,activate,
  replica_state}`) are dumb + idempotent; THIS module is the controller that decides
  *when* to transport a freshly-built shard set and activate it (manifest §1.1 — a
  primitive executes, the control plane decides). Driven by
  `OpsCenter.Jobs.MeiliReplicationTick` (`*/2`).

  B-3420: activation also cancels the task queue inherited from the builder's
  snapshot (`cancel_inherited_tasks/2`), so a serving node never re-indexes a
  batch the builder is already working.

  ## The two-phase cadence

    * **Transport (B-279, `transport_once/0`)** — watermark-gated (B-297): only
      when the build host's index has advanced past every serving host AND the
      builder is idle, quiesce the build → snapshot the consistent `data.ms` →
      resume → incremental `send -i` from each serving host's confirmed base into
      its recv-**base** dataset (never the live served clone) → base-aware GC via
      `MeiliBaseLifecycle` so the `send -i` chain never breaks and never leaks
      (the B-195/B-205 fix). Non-disruptive: nothing a serving host serves changes.

    * **Activation (B-280, `activate_once/0`)** — the only disruptive step. A
      cooperative rolling restart-import (`MeiliActivation.next_action/2`,
      `gate_out → activate → verify → return`) that takes at most one serving host
      out of the search pool at a time, so the peer keeps serving (zero search
      downtime). `meili_activate` stops the unit before cloning, so the old
      B-195 live-clone-adopt failure class is structurally absent.

  ## Enablement (config knobs, not env vars — B-406)

  `transport_enabled?/0` + `activation_enabled?/0` come from
  `config :ops_center, :meili_replication` — **ON by default in prod** (baked in
  `runtime.exs`), OFF everywhere else. They used to be gated on the transient
  `MEILI_TRANSPORT_ENABLED` / `MEILI_ACTIVATION_ENABLED` VM env vars, which an
  ops_center deploy silently dropped → serving frozen 3 days (B-406). The env vars
  remain as an emergency kill switch (`=false` disables). `serving_targets` +
  topology also come from that config block.

  > **History (B-281):** the legacy B-195 doc-count primary→replica clone-adopt
  > cadence (`replicate_once/0`) that this module originally drove was retired once
  > the sharded build/serve topology (B-278/B-279/B-280) went live — serving hosts
  > receive *bytes* (a quiesced whole `data.ms`), not documents, and never
  > clone-adopt under a running Meili. `topology/0` + `replica_state/0` are retained
  > for `MeilisearchSyncCheck` observation.
  """
  alias OpsCenter.ControlPlane.MeiliActivation
  alias OpsCenter.ControlPlane.MeiliBaseLifecycle
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Topology

  require Logger

  @rpc_module Fusebox.ControlPlane
  @rpc_state_timeout 15_000
  @rpc_watermark_timeout 10_000
  # Observe-only status read used from a monitoring rule (`MeiliShipFailing`),
  # which runs under a 15s per-rule budget (B-447). Kept well below that so a slow
  # build box degrades to `:unknown` (no finding) rather than blowing the budget.
  @rpc_status_timeout 5_000
  @container_port 7701
  # B-303: `be_meilisearch` names its members relative to each host's HAProxy.
  @meili_local "meili-local"
  @meili_peer "meili-peer"

  @typedoc "A replica's config: which server + its recv-base/live ZFS dataset names."
  @type replica :: %{
          server: String.t(),
          base_dataset: String.t(),
          live_dataset: String.t(),
          live_mountpoint: String.t()
        }

  @doc "Is the replication cadence live? Default false — ships dark until the cutover."
  @spec enabled?() :: boolean()
  def enabled?, do: cfg(:enabled, false)

  @doc "The primary (index-writer / ingest) server name."
  @spec primary_server() :: String.t() | nil
  def primary_server, do: cfg(:primary_server, nil)

  @doc "Replica configs (server + dataset names)."
  @spec replicas() :: [replica()]
  def replicas, do: cfg(:replicas, [])

  @doc """
  Meili servers + their roles, for observation (`MeilisearchSyncCheck`). With the
  LIVE B-279 transport cadence configured: the build box (`:build`) + each serving
  target (`:serving`, with its dataset cfg so received/adopted hwms are readable —
  the B-451 leftover). With the retired B-195 replication on: primary + replicas.
  Otherwise the `MEILISEARCH_SERVERS`-style list as `:standalone`.
  """
  @spec topology() :: [%{server: String.t(), role: atom(), replica: map() | nil}]
  def topology do
    cond do
      transport_enabled?() and serving_targets() != [] ->
        [%{server: build_server(), role: :build, replica: nil}] ++
          Enum.map(serving_targets(), &%{server: &1.server, role: :serving, replica: &1})

      enabled?() ->
        [%{server: primary_server(), role: :primary, replica: nil}] ++
          Enum.map(replicas(), &%{server: &1.server, role: :replica, replica: &1})

      true ->
        Enum.map(standalone_servers(), &%{server: &1, role: :standalone, replica: nil})
    end
  end

  @doc "Fusebox-reported received/adopted HWM for a replica (best-effort; nils on error)."
  @spec replica_state(replica()) :: %{
          received_hwm: String.t() | nil,
          adopted_hwm: String.t() | nil
        }
  def replica_state(%{server: server} = replica) do
    case rpc(server, :meili_replica_state, [target_opts(replica)], @rpc_state_timeout) do
      %{received_hwm: _} = s -> s
      {:ok, %{received_hwm: _} = s} -> s
      _ -> %{received_hwm: nil, adopted_hwm: nil}
    end
  end

  defp standalone_servers, do: Application.get_env(:ops_center, :meilisearch_servers, [])

  # Monotonic, sortable snapshot id (so `send -i <prev> <this>` is well-ordered and
  # the snapshot list sorts by it). Microsecond UTC — fine even for sub-second ticks.
  @doc false
  def new_hwm, do: DateTime.utc_now() |> DateTime.to_iso8601() |> String.replace([":", "."], "")

  # ==========================================================================
  # B-279: build → serve shard transport (ships dark; the B-281 successor to the
  # doc-count `replicate_once/0` cadence above). Source = the build host (the build host,
  # sole sharded indexer); targets = serving hosts' recv-BASE datasets. The live
  # served `data.ms` is NEVER touched here — activation (restart-import) is B-280.
  # GC is base-aware via `MeiliBaseLifecycle` so the incremental `send -i` chain
  # never breaks and never leaks (the B-195/B-205 fix).
  # ==========================================================================

  @typedoc "A transport target: a serving host + its recv-base dataset."
  @type target :: %{server: String.t(), base_dataset: String.t()}

  @doc "Is the B-279 transport cadence live? Default false — ships dark until cutover."
  @spec transport_enabled?() :: boolean()
  def transport_enabled?, do: cfg(:transport_enabled, false)

  @doc """
  The build host (sole sharded indexer, B-278), from config (`:build_server`,
  or the `MEILI_BUILD_SERVER` env override). `nil` when not configured: the
  transport cadence is then off and observers that scope by the build host
  evaluate nothing. There is deliberately no literal fallback — a fallback
  host name nobody exercises goes stale and points alerts at the wrong host.
  """
  @spec build_server() :: String.t() | nil
  def build_server, do: cfg(:build_server, nil)

  @doc "Transport targets (serving hosts + their recv-base datasets)."
  @spec serving_targets() :: [target()]
  def serving_targets, do: cfg(:serving_targets, [])

  @doc "Newest snapshots retained on the build box beyond the confirmed bases (rollback budget)."
  @spec rollback_budget() :: non_neg_integer()
  def rollback_budget, do: cfg(:rollback_budget, 3)

  @doc """
  B-454 staleness budget: once the OLDEST confirmed recv-base is older than this,
  a busy builder no longer defers the ship — the gate forces one cycle anyway
  (the quiesce pauses all writers, so the drain converges even mid-backfill).
  Under continuous indexing this bounds serving staleness to ~this value instead
  of starving forever. Default 2h; `MEILI_TRANSPORT_MAX_STALENESS_MIN` overrides.
  """
  @spec transport_max_staleness_ms() :: non_neg_integer()
  def transport_max_staleness_ms, do: cfg(:transport_max_staleness_ms, to_timeout(hour: 2))

  @doc """
  B-454 cooldown after a FAILED (or partially failed) transport cycle before
  staleness may force another one — a forced retry every 2-min tick against a
  cycle that keeps failing (e.g. a builder mid multi-hour settings reindex that
  cannot drain) would pause/resume-thrash the builder. Default 30 min.
  """
  @spec transport_force_cooldown_ms() :: non_neg_integer()
  def transport_force_cooldown_ms, do: cfg(:transport_force_cooldown_ms, to_timeout(minute: 30))

  @doc """
  B-454 option 1: when a ship is FORCED (serving stale past budget while the
  builder indexes continuously), the build box takes a crash-consistent LIVE
  snapshot instead of a quiesce-to-zero. The latter cannot converge — or crashes
  (`{:quiesce_failed, ""}`, 2026-07-07) — under sustained indexing, so the forced
  ship never landed and serving froze for days. ZFS/LMDB snapshots are atomic even
  mid-write, so a live snapshot is a valid, importable dataset. Default true; set
  `transport_force_live_snapshot: false` to revert to the old force-quiesce path.
  Only affects FORCED cycles — a normal idle-detected `:ship` still quiesces.
  """
  @spec transport_force_live_snapshot?() :: boolean()
  def transport_force_live_snapshot?, do: cfg(:transport_force_live_snapshot, true)

  @doc """
  Run one B-279 transport cycle: quiesce the build → snapshot → resume → `send -i`
  to each target's recv base from its confirmed base → base-aware GC. Ships dark
  (`transport_enabled?/0`). `rpc_fun` (server, fun, args, timeout) is injectable
  for tests and defaults to the live fusebox RPC path. Never raises across RPC.
  """
  @spec transport_once((String.t(), atom(), list(), timeout() -> term())) ::
          {:ok, term()} | {:error, term()}
  def transport_once(rpc_fun \\ &rpc/4) do
    cond do
      not transport_enabled?() -> {:ok, :disabled}
      serving_targets() == [] -> {:ok, :no_targets}
      true -> gated_transport(rpc_fun)
    end
  end

  # B-297: watermark gate — the EXPENSIVE part of a cycle is the quiesce (pause the
  # builder + drain its Meili task queue). Don't pay it on a blind `*/2` timer; pay
  # it only when the build index has actually advanced past what's serving AND the
  # builder is idle (so the quiesce is near-instant). Cheap pre-check: one Meili
  # `/tasks` read per host, no quiesce. Build vs serving task-uids are directly
  # comparable (the served set is a `zfs clone` of the build's `data.ms`). NOTE:
  # transport delivers to the recv-BASE; serving only advances once activation
  # (B-280) promotes it — so transport + activation must be enabled together, or
  # the gate stays `:ship` until activation catches serving up. Idle no-op ticks
  # cost two HTTP reads and zero quiesce — the whole point.
  defp gated_transport(rpc_fun) do
    build = build_server()
    build_wm = index_watermark(build, rpc_fun)
    target_wms = Enum.map(serving_targets(), fn %{server: s} -> index_watermark(s, rpc_fun) end)

    case transport_decision(build_wm, target_wms) do
      :ship ->
        do_transport(rpc_fun)

      :busy ->
        deferred_or_force(rpc_fun, :busy)

      :no_change ->
        deferred_or_force(rpc_fun, :no_change)

      # B-1959 follow-up (2026-10-12): an unreadable TARGET watermark is what a
      # reseeded host looks like. `reset_meili_replica` stops its Meili, so
      # `/tasks` can't answer, and a blanket `:unknown` skipped the very full
      # send the reset was for (a serving host sat out of the pool, nothing shipping).
      # The staleness override already handles this safely: it forces only on a
      # definitive "never received" or an over-budget base, and refuses on any
      # base READ failure. An unreadable BUILD watermark still never ships.
      :unknown ->
        if build_readable?(build_wm),
          do: deferred_or_force(rpc_fun, :unknown),
          else: {:ok, :unknown}

        # (the old `other ->` catch-all was unreachable: the clauses above
        # enumerate every watermark status — Elixir 1.20's type system flags it)
    end
  end

  defp build_readable?(%{uid: uid}) when not is_nil(uid), do: true
  defp build_readable?(_build_wm), do: false

  # B-454: a busy builder DEFERS a ship — it must not STARVE it. Pre-B-454 the
  # `:busy` branch was terminal: the build host indexes continuously (backfills + the
  # api tail), `pending` was almost never 0, and the whole fleet's serving corpus
  # froze for ~16h at a stretch. Now, when the OLDEST confirmed recv-base exceeds
  # the staleness budget, we ship anyway: the quiesce pauses every writer
  # (example_app e06aebf4), so the drain is a finite backlog rather than a race.
  # Cost model: at most one forced quiesce per budget window (bases refresh at
  # send completion), and a cooldown after a failed cycle prevents pause/resume
  # thrash against a drain that genuinely cannot converge yet.
  #
  # B-460: `:no_change` gets the SAME staleness override. The uid comparison in
  # transport_decision/2 assumes build and serving share a task lineage, but the
  # serving hosts' own api-tail writes bump their local uids — hours after a
  # clone they overtake the builder's and the gate reads "caught up" forever
  # (proven live 2026-07-05: build uid 255_772 vs serving 261_902/259_623 while
  # the builder sat 3.9M docs ahead). A genuinely-caught-up fleet pays at most
  # one near-empty incremental per budget window; an inverted-uid fleet gets
  # unstuck instead of starving behind a false "no change".
  defp deferred_or_force(rpc_fun, deferred_reason) do
    base_reads = Enum.map(serving_targets(), &read_confirmed_base(&1, rpc_fun))

    case stale_decision(
           base_reads,
           System.system_time(:millisecond),
           transport_max_staleness_ms()
         ) do
      :force ->
        case force_cooldown(rpc_fun) do
          :go ->
            Logger.warning(
              "MeiliReplication.transport: serving base beyond the #{div(transport_max_staleness_ms(), 60_000)}min staleness budget — forcing a ship despite the #{inspect(deferred_reason)} gate (B-454/B-460)",
              bases: inspect(base_reads)
            )

            do_transport(rpc_fun, _forced? = true)

          {:hold, why} ->
            {:ok, {deferred_reason, why}}
        end

      _fresh_or_unknown ->
        {:ok, deferred_reason}
    end
  end

  @doc """
  B-454 pure staleness override, from each serving host's confirmed-base read
  (`{:ok, hwm}` / `{:ok, nil}` / `:error`):

    * `:unknown` — any read FAILED → never force on incomplete information,
    * `:force`   — a host has no base at all (its first full send is owed), or the
      oldest base is older than `budget_ms` (a non-numeric legacy hwm counts as
      infinitely old — it predates the ms-epoch naming),
    * `:fresh`   — every base is within budget → stay `:busy`.
  """
  @spec stale_decision([{:ok, String.t() | nil} | :error], integer(), non_neg_integer()) ::
          :force | :fresh | :unknown
  def stale_decision(base_reads, now_ms, budget_ms) do
    cond do
      base_reads == [] -> :unknown
      Enum.any?(base_reads, &(&1 == :error)) -> :unknown
      Enum.any?(base_reads, &(&1 == {:ok, nil})) -> :force
      Enum.any?(base_reads, fn {:ok, hwm} -> base_age_ms(hwm, now_ms) > budget_ms end) -> :force
      true -> :fresh
    end
  end

  defp base_age_ms(hwm, now_ms) do
    case Integer.parse(hwm) do
      {ms, ""} -> now_ms - ms
      _ -> :infinity
    end
  end

  # Hold a forced ship while the last cycle FAILED recently (quiesce timeout, a
  # per-target send error) — retrying a doomed cycle every 2-min tick would
  # pause/resume-thrash the builder. A *successful* last cycle needs no cooldown:
  # it refreshed the bases, so `stale_decision` won't force again for a full
  # budget window anyway.
  defp force_cooldown(rpc_fun) do
    case rpc_fun.(build_server(), :meili_transport_status, [], @rpc_state_timeout) do
      %{phase: :running} ->
        # do_transport would return :transport_in_progress; report it as the hold.
        {:hold, :transport_in_progress}

      %{result: result, started_at: started_at} = _status when is_integer(started_at) ->
        recent? =
          System.system_time(:second) - started_at < div(transport_force_cooldown_ms(), 1000)

        if cycle_failed?(result) and recent?, do: {:hold, :force_cooldown}, else: :go

      _ ->
        :go
    end
  end

  # A cycle is failed for cooldown purposes on a hard error OR any per-target
  # send error inside an {:ok, ...} envelope (the B-453 partial-failure shape).
  defp cycle_failed?({:error, _}), do: true

  defp cycle_failed?({:ok, %{targets: targets}}) when is_list(targets),
    do: Enum.any?(targets, fn {_server, result} -> not (result == :ok or match?({:ok, _}, result)) end)

  defp cycle_failed?(_), do: false

  @doc """
  B-453: the LAST transport cycle's per-serving-host `send` result, normalized for
  the `Rules.MeiliShipFailing` alert. Best-effort — one short RPC to the build box.

  Returns:

    * `:unknown` — transport disabled, the build box unreachable, or no cycle has
      completed yet. Nothing to judge; the alert stays quiet rather than fire blind.
    * `[%{server: String.t(), ok?: boolean(), error: term() | nil}]` — one entry
      per host in the last cycle's `targets` (the per-host `send` results).

  A whole-cycle failure (`{:error, {:quiesce_failed | :snapshot_failed | :crashed,
  _}}` — no per-host send ran) is deliberately NOT surfaced here; it is
  `last_cycle_failure/1` and `Rules.MeiliTransportFailing` (B-3510). Until then
  it was assumed covered by `MeiliServingStale`, which stayed silent through a
  46 h quiesce outage in December 2026. THIS signal is specifically the per-host `send`
  divergence that was previously silent — one host failing every cycle while the
  other shows `:ok` (a serving host's 4-day frozen snapshot, 2026-07-02). `rpc_fun` is
  injectable for tests. Never raises.
  """
  @spec last_ship_results((String.t(), atom(), list(), timeout() -> term())) ::
          :unknown | [%{server: String.t(), ok?: boolean(), error: term() | nil}]
  def last_ship_results(rpc_fun \\ &rpc/4) do
    with true <- transport_enabled?(),
         %{result: {:ok, %{targets: targets}}} when is_list(targets) <-
           rpc_fun.(build_server(), :meili_transport_status, [], @rpc_status_timeout) do
      Enum.map(targets, &normalize_ship_result/1)
    else
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  end

  @doc """
  B-3510: whether the build box's LAST transport cycle failed as a whole —
  before any per-host send ran (`{:error, {:quiesce_failed | :snapshot_failed |
  :crashed, _}}` and the like), the class `last_ship_results/1` leaves out.

  On 2026-12-06 example_app removed `MeiliQuiesce`; every cycle then failed at
  quiesce for ~46 h. No snapshot was cut, so the builder's and the serving hosts'
  hwms stayed equal (MeiliShipLag read zero lag), no per-host send ran
  (MeiliShipFailing had nothing to read), and nothing alerted.

  Returns:

    * `:unknown` — transport disabled, the build box unreachable, a cycle still
      running, or no cycle has completed yet;
    * `:ok` — the last cycle did not fail as a whole (per-host send errors are
      `last_ship_results/1`'s, not this);
    * `{:failed, reason, started_at}` — `started_at` in unix seconds, or `nil`.

  `rpc_fun` is injectable for tests. Never raises.
  """
  @spec last_cycle_failure((String.t(), atom(), list(), timeout() -> term())) ::
          :unknown | :ok | {:failed, term(), integer() | nil}
  def last_cycle_failure(rpc_fun \\ &rpc/4) do
    if transport_enabled?() do
      build_server()
      |> rpc_fun.(:meili_transport_status, [], @rpc_status_timeout)
      |> classify_cycle_status()
    else
      :unknown
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  @doc false
  # Public for testing: classify one `meili_transport_status` reply.
  def classify_cycle_status(%{phase: :running}), do: :unknown

  def classify_cycle_status(%{result: {:error, reason}} = status), do: {:failed, reason, started_at(status)}

  def classify_cycle_status(%{result: {:ok, _}}), do: :ok
  def classify_cycle_status(%{result: :ok}), do: :ok
  def classify_cycle_status(_), do: :unknown

  defp started_at(%{started_at: t}) when is_integer(t), do: t
  defp started_at(_), do: nil

  # A `targets` entry is `{server, send_result}` where `send_result` is
  # `send_meili/4`'s `:ok | {:error, term}` (same success test as `cycle_failed?/1`).
  defp normalize_ship_result({server, res}) do
    ok? = res == :ok or match?({:ok, _}, res)
    %{server: to_string(server), ok?: ok?, error: if(ok?, do: nil, else: res)}
  end

  @doc """
  B-297 pure transport gate (level-triggered, reconciler-style). Decides whether a
  transport cycle is warranted from the observed build + serving Meili watermarks
  (`%{uid, pending}` maps, or `nil` when unreadable):

    * `:unknown`   — any watermark unreadable → skip (observe, don't quiesce blind),
    * `:no_change` — build `uid <= min(serving uids)` → caught up, no quiesce,
    * `:busy`      — build advanced but `pending > 0` → a write is mid-flight, wait,
    * `:ship`      — build advanced AND idle → quiesce + snapshot + send.
  """
  @spec transport_decision(map() | nil, [map() | nil]) :: :unknown | :no_change | :busy | :ship
  def transport_decision(build_wm, target_wms) do
    cond do
      is_nil(build_wm) or is_nil(build_wm[:uid]) -> :unknown
      target_wms == [] -> :unknown
      Enum.any?(target_wms, &(is_nil(&1) or is_nil(&1[:uid]))) -> :unknown
      build_wm[:uid] <= target_wms |> Enum.map(& &1[:uid]) |> Enum.min() -> :no_change
      (build_wm[:pending] || 0) != 0 -> :busy
      true -> :ship
    end
  end

  # Cheap, non-quiescing content watermark for a host's local Meili (B-297). `nil`
  # on any read failure (the gate treats that as `:unknown` → skip, never quiesce).
  defp index_watermark(server, rpc_fun) do
    case rpc_fun.(server, :meili_index_watermark, [], @rpc_watermark_timeout) do
      {:ok, %{uid: _, pending: _} = wm} -> wm
      _ -> nil
    end
  end

  # B-302: trigger + observe, never a long synchronous cross-host RPC. The build
  # host runs the cycle (quiesce → snapshot → resume → send -i) ASYNC + host-local
  # (`Fusebox.MeiliTransport`); ops_center only makes SHORT RPCs — `status` to
  # observe, `transport_start` to kick one off, and the base-aware GC (short `zfs`
  # ops). This is why driving the cycle step-by-step over the dist link (the old
  # path) `:nodedown`ed: a multi-second/minute RPC spans a dist blip. See B-302.
  defp do_transport(rpc_fun, forced? \\ false) do
    build = build_server()
    # B-454 option 1: a FORCED ship snapshots the live dataset (no quiesce) so a
    # continuously-indexing builder can't block it. A normal idle `:ship` still
    # quiesces for the cleanest boundary.
    live? = forced? and transport_force_live_snapshot?()

    case rpc_fun.(build, :meili_transport_status, [], @rpc_state_timeout) do
      %{phase: :running} ->
        {:ok, :transport_in_progress}

      %{phase: :idle} = status ->
        # GC the previous cycle's snapshots (base-aware, short RPCs), then kick off a
        # new async cycle. The build host owns the long work from here.
        gc = run_base_gc(build, rpc_fun)
        _ = run_recv_gc(rpc_fun)
        targets = Enum.map(serving_targets(), &transport_target(&1, rpc_fun))

        case rpc_fun.(
               build,
               :meili_transport_start,
               [targets, [live_snapshot: live?]],
               @rpc_state_timeout
             ) do
          {:ok, :started} ->
            {:ok,
             %{
               started: true,
               forced: forced?,
               live: live?,
               gc: gc,
               last: Map.get(status, :result)
             }}

          {:ok, :already_running} ->
            {:ok, :transport_in_progress}

          other ->
            {:error, {:transport_start_failed, other}}
        end

      other ->
        {:error, {:transport_status_unexpected, other}}
    end
  end

  # Build one transport target for `Fusebox.MeiliTransport.start_cycle/2`: the recv
  # base + its CONFIRMED `send -i` base (`from_hwm`, nil for a first full send). The
  # build host does the actual `send` host-local + over SSH.
  defp transport_target(%{server: server, base_dataset: base} = target, rpc_fun) do
    %{
      server: server,
      ssh_target: "root@#{Topology.wireguard_ip(server)}",
      peer_dataset: base,
      # B-767: the receiver's fusebox node, so the build box can pre-flight THIS
      # host's pool headroom before streaming a multi-GiB increment at it. The
      # replication SSH key is pinned to a `zfs recv`-only forced command (B-194),
      # so BEAM RPC is the only channel that can ask.
      peer_node: Topology.fusebox_node(server),
      from_hwm: target_confirmed_base(target, rpc_fun)
    }
  end

  # Base-aware GC on the build box, EVERY cycle (the B-205 fix — never gated on a
  # send succeeding), protecting each target's confirmed base (the B-195 fix). The
  # `safe?/2` re-check aborts the GC rather than ever break an incremental chain.
  defp run_base_gc(build, rpc_fun) do
    case base_gc_plan(build, rpc_fun) do
      {:ok, plan, _bases} ->
        _ = rpc_fun.(build, :meili_gc_keeping, [plan.keep, []], @rpc_state_timeout)
        plan.destroy

      {:skip, {:confirmed_base_read_failed, reads}} ->
        Logger.warning(
          "MeiliReplication.transport: a serving host's confirmed-base read failed — GC skipped this cycle (won't risk destroying a base a host still needs)",
          reads: inspect(reads)
        )

        []

      {:skip, {:unsafe_plan, bases}} ->
        Logger.error(
          "MeiliReplication.transport: gc_plan would destroy a confirmed base — GC skipped",
          bases: inspect(bases)
        )

        []

      {:skip, _} ->
        []
    end
  end

  # The read-only core of the build-box base GC — the per-host confirmed-base
  # reads, the existing-snapshot list, and the `safe?`-checked keep/destroy plan —
  # WITHOUT issuing any destroy. Shared by `run_base_gc/2` (which then executes the
  # keep-set) and the public `gc_preview/1` (the B-630 host-storage backstop's
  # shadow surface). Returns `{:ok, plan, bases}` or `{:skip, reason}` under the
  # same guards the per-cycle GC applies.
  #
  # B-453: a `:error` read means a host's confirmed base is *unknown* this cycle —
  # skip rather than compute a destroy set from incomplete info (`gc_plan` would
  # drop the unreadable host and, past rollback_budget, destroy a base it still
  # needs for `send -i` — the stuck-at-old-base state a serving host hit 2026-07-02).
  defp base_gc_plan(build, rpc_fun) do
    reads = Enum.map(serving_targets(), &read_confirmed_base(&1, rpc_fun))
    existing = rpc_fun.(build, :meili_snapshot_list, [[]], @rpc_state_timeout)

    cond do
      Enum.any?(reads, &(&1 == :error)) ->
        {:skip, {:confirmed_base_read_failed, reads}}

      not is_list(existing) ->
        {:skip, :snapshot_list_unavailable}

      true ->
        bases = Enum.map(reads, fn {:ok, hwm} -> hwm end)
        plan = MeiliBaseLifecycle.gc_plan(existing, bases, rollback_budget())

        if MeiliBaseLifecycle.safe?(plan, bases),
          do: {:ok, plan, bases},
          else: {:skip, {:unsafe_plan, bases}}
    end
  end

  @doc """
  B-630 read-only preview of the build-box base GC this cycle would perform,
  destroying NOTHING. `{:ok, %{keep: [...], destroy: [...]}}` or `{:skip, reason}`
  under the same guards `run_base_gc/2` applies before it would destroy. The
  host-storage backstop Converger uses this as its shadow/diagnose surface — the
  `destroy` list is what a stalled per-cycle GC has let pile up.
  """
  @spec gc_preview((String.t(), atom(), list(), timeout() -> term())) ::
          {:ok, MeiliBaseLifecycle.gc_plan()} | {:skip, term()}
  def gc_preview(rpc_fun \\ &rpc/4) do
    case base_gc_plan(build_server(), rpc_fun) do
      {:ok, plan, _bases} -> {:ok, plan}
      {:skip, reason} -> {:skip, reason}
    end
  end

  @doc """
  B-630 backstop: run the build-box base GC pass NOW, independent of a transport
  cycle. The per-cycle GC lives INSIDE `MeiliReplicationTick`, so when the tick
  stalls (the build host under memory pressure, 2026-07-15: 130 GiB of un-GC'd
  `@meili-<hwm>` snapshots filled the pool), GC stalls with it. This is the
  pressure-triggered safety net — identical policy + `safe?` re-check as the
  per-cycle GC (`run_base_gc/2`), so it can never break an incremental chain even
  racing the tick. Scoped to the build box (where the leak was); the serving-host
  recv GC stays with the per-cycle path. Returns the destroyed hwm list.
  """
  @spec run_gc_now((String.t(), atom(), list(), timeout() -> term())) :: [
          MeiliBaseLifecycle.hwm()
        ]
  def run_gc_now(rpc_fun \\ &rpc/4), do: run_base_gc(build_server(), rpc_fun)

  # B-497: GC each serving host's RECEIVE-side snapshots. `run_base_gc/2` prunes
  # only the BUILD box (protecting each host's confirmed base); the serving hosts'
  # recv bases (`rpool/meili_recvbase`) were never pruned and grew unbounded —
  # a serving host accumulated 119 snapshots / 155G, hit its 320G quota, and every
  # incremental `zfs receive` failed, freezing its served corpus (2026-07-08).
  #
  # Keep the newest `rollback_budget` snapshots per host — which always includes
  # the `received_hwm` the next `send -i` bases on (the send's `from_hwm` is that
  # same `received_hwm`, read fresh each cycle; the budget is the slack). Runs
  # only at `phase: :idle` (no receive in flight). Best-effort short RPCs like the
  # build-box GC; a host that fails just retries next cycle.
  defp run_recv_gc(rpc_fun) do
    Enum.each(serving_targets(), fn %{server: server, base_dataset: base} ->
      _ =
        rpc_fun.(server, :meili_gc, [rollback_budget(), [base_dataset: base]], @rpc_state_timeout)
    end)
  end

  # Read one serving host's confirmed base, distinguishing a *successful* read of
  # "never received" (`{:ok, nil}`) from an RPC *failure* (`:error`) — the two must
  # not be conflated for GC (B-453).
  defp read_confirmed_base(%{server: server, base_dataset: base}, rpc_fun) do
    case rpc_fun.(server, :meili_replica_state, [[base_dataset: base]], @rpc_state_timeout) do
      %{received_hwm: hwm} -> {:ok, hwm}
      {:ok, %{received_hwm: hwm}} -> {:ok, hwm}
      _ -> :error
    end
  end

  # Send-path variant: the `from_hwm` for a `send -i`. A failed read (or a host
  # that never received) both collapse to `nil` = "do a full send", which is
  # safe-if-wasteful on the send path (unlike GC, where the distinction matters).
  defp target_confirmed_base(target, rpc_fun) do
    case read_confirmed_base(target, rpc_fun) do
      {:ok, hwm} -> hwm
      :error -> nil
    end
  end

  @doc """
  B-279 acceptance #4 — per-dataset base-snapshot usage for `/drift`, so a
  leaking GC is visible *before* it bites (the B-205 incident — rpool/meili to
  519 G / 441 snapshots — was half-caused by this number being invisible).

  Reads the build box's snapshot dataset (`role: :build`) + each serving target's
  recv-base (`role: :serving`) via the fusebox `meili_snapshot_usage` primitive.
  Best-effort: an unreadable host yields an entry with `error: true` rather than
  vanishing (a missing serving host is itself drift worth seeing). Never raises.
  `rpc_fun` is injectable for tests.

  Returns `[]` until the transport topology is configured (`serving_targets`
  empty = fully dark) so it costs no RPCs while the cadence ships dark.
  """
  @spec snapshot_usage((String.t(), atom(), list(), timeout() -> term())) :: [map()]
  def snapshot_usage(rpc_fun \\ &rpc/4) do
    case serving_targets() do
      [] ->
        []

      targets ->
        build = usage_entry(build_server(), :build, [], rpc_fun)

        serving =
          Enum.map(targets, fn %{server: s, base_dataset: ds} ->
            usage_entry(s, :serving, [base_dataset: ds], rpc_fun)
          end)

        [build | serving]
    end
  end

  defp usage_entry(server, role, opts, rpc_fun) do
    case rpc_fun.(server, :meili_snapshot_usage, [opts], @rpc_state_timeout) do
      %{snapshot_count: _} = u ->
        Map.merge(u, %{server: server, role: role})

      {:ok, %{snapshot_count: _} = u} ->
        Map.merge(u, %{server: server, role: role})

      _ ->
        %{
          server: server,
          role: role,
          dataset: opts[:base_dataset],
          snapshot_count: nil,
          usedbysnapshots_bytes: nil,
          newest_hwm: nil,
          error: true
        }
    end
  end

  # ==========================================================================
  # B-280: cooperative rolling restart-import ACTIVATION (ships dark). Drives the
  # pure `MeiliActivation` sequencer — one disruptive step per tick, structurally
  # never both serving hosts out of the pool — against the fusebox primitives
  # (`meili_activate`, `meili_pool_out/in`, `meili_pool_state`). The transport
  # (`transport_once/0`) delivers bytes into each host's recv-base; THIS turns a
  # delivered set live with zero search downtime.
  # ==========================================================================

  @rpc_activate_timeout 120_000

  @doc "Is the B-280 rolling activation cadence live? Default false — ships dark until the cutover."
  @spec activation_enabled?() :: boolean()
  def activation_enabled?, do: cfg(:activation_enabled, false)

  @doc """
  B-307 activation-lag hysteresis (ms): a serving host whose live index is within
  this of the target is left in-pool (converged), not rolled. Decouples activation
  frequency from ship frequency so a fast-advancing target no longer thrashes the
  restart-import every tick. MUST stay well above Meili's restart+import time so
  a host is in-pool the vast majority of ticks.

  B-1959: 4 h (was 10 min). Every activation is a fresh clone, so the host comes
  back with an empty page cache and its first searches fault the index in from
  disk one page at a time (measured on the B-1939 trial: p99 44–53 s on a 1 ms
  volume, 4.5 s on a serving host's NVMe, against ~0.5 s warm). At 10 min nearly every
  ~35-min ship rolled both hosts, about 40 cold starts per host per day, for a
  corpus whose sources publish daily. 4 h keeps search within a few hours of the
  builder at about 6 rolls per host per day. The served set is also aged by the
  clock (`MeiliActivation.next_action/4`), so a refused receive cannot freeze a
  host below the threshold. Keep `threshold + ship_interval_ms` under
  `MeiliServingStale`'s 8 h warn.
  """
  @spec activation_lag_threshold_ms() :: non_neg_integer()
  def activation_lag_threshold_ms, do: cfg(:activation_lag_threshold_ms, to_timeout(hour: 4))

  @doc """
  B-1061: how far apart successive snapshots land, in ms. The *observed* ship
  cadence, not a schedule — transport ships when the builder has advanced and is
  not busy, so nothing in the system declares this interval. This is the place
  it gets declared.

  It exists because monitoring needs a floor that the healthy steady state
  cannot cross. A serving host is normally **one snapshot behind** for part of
  every cycle: it has received the newest snapshot and is still serving the
  previous one. That is not lag, it is the cycle. So the smallest lag that can
  possibly indicate a fault is "more than one snapshot behind", and that is a
  function of cadence — a quantity `activation_lag_threshold_ms` (which answers
  the different question "how far behind before I roll?") says nothing about.

  `MeiliActivationLag` floored its warn at 3x the activation threshold = 30 min,
  and the fleet's cadence turned out to be ~32 min, so one-behind breached by
  construction. On 2026-08-11 a serving host and a serving host each fired at exactly 32.0 min
  while the other was fully caught up — two healthy hosts taking turns being one
  snapshot behind, alerting on it every time.

  Default 35 min, above the ~32 min observed on the 2026-08 fleet. If the
  cadence changes materially, change it here: one writer for the fact, and the
  alert's floor moves with it.
  """
  @spec ship_interval_ms() :: non_neg_integer()
  def ship_interval_ms, do: cfg(:ship_interval_ms, to_timeout(minute: 35))

  @doc """
  Run one activation step: observe each serving host's activation state, ask
  `MeiliActivation.next_action/2` for the single next move, **assert the
  zero-downtime invariant** (`at_most_one_out?/1`), then dispatch exactly one
  primitive. The roll completes over several ticks (idempotent — the decision is a
  pure function of observed state, so a crash mid-roll resumes correctly). Ships
  dark (`activation_enabled?/0`). `rpc_fun`/`ready_fun` injectable for tests.
  """
  @spec activate_once(
          (String.t(), atom(), list(), timeout() -> term()),
          (String.t() -> boolean()),
          (String.t() -> :ok | {:error, term()})
        ) :: {:ok, term()} | {:error, term()}
  def activate_once(rpc_fun \\ &rpc/4, ready_fun \\ &meili_ready_http?/1, cancel_fun \\ &cancel_inherited_tasks/1) do
    cond do
      not activation_enabled?() -> {:ok, :disabled}
      serving_targets() == [] -> {:ok, :no_targets}
      true -> do_activate(rpc_fun, ready_fun, cancel_fun)
    end
  end

  defp do_activate(rpc_fun, ready_fun, cancel_fun) do
    hosts = Enum.map(serving_targets(), &activation_state(&1, rpc_fun, ready_fun))
    target = activation_target(hosts)

    # Gate the *action*, not the tick. In the healthy path `next_action/3` only
    # emits `:gate_out` from an all-in-pool state, so `at_most_one_out?` holds by
    # construction. But if a stale/racy observation (or a HAProxy reload dropping a
    # runtime `maint`) has left ≥2 hosts out, aborting here freezes forever — the
    # B-549 deadlock (both `maint` ~29 h, 2026-07-09). Instead RECOVER: pool one
    # host back in (non-disruptive; never a restart while the peer is out), and let
    # the normal roll resume next tick.
    action =
      if MeiliActivation.at_most_one_out?(hosts) do
        MeiliActivation.next_action(
          hosts,
          target,
          activation_lag_threshold_ms(),
          System.os_time(:millisecond)
        )
      else
        Logger.warning(
          "MeiliReplication.activate: #{Enum.count(hosts, &(&1.in_pool == false))} hosts out of pool — recovering via pool-in (B-549)",
          hosts: inspect(hosts)
        )

        MeiliActivation.recover_over_committed(hosts)
      end

    log_activation_phase(action, target, hosts)

    {:ok,
     %{
       target: target,
       action: apply_activation(action, dispatch_hwm(action, hosts, target), rpc_fun, cancel_fun)
     }}
  end

  # B-307: per-roll activation telemetry — one structured line per DISRUPTIVE phase
  # (gate_out / activate / verify / return), quiet on :converged/:wait. In
  # VictoriaLogs the gate_out→return timestamps for a server give its out-of-pool
  # duration (Meili restart+import time), and `lag_ms` the drift that triggered the
  # roll — the data that sizes the activation-lag threshold and how low
  # `transport_max_staleness_ms` can safely go for fresher serving (the next step).
  defp log_activation_phase({phase, server}, target, hosts) when phase in [:gate_out, :activate, :verify, :return] do
    activated = with %{activated_hwm: a} <- Enum.find(hosts, &(&1.server == server)), do: a
    received = with %{received_hwm: r} <- Enum.find(hosts, &(&1.server == server)), do: r

    Logger.info(
      "meili_activation phase=#{phase} server=#{server} target=#{target} " <>
        "activated=#{activated} received=#{received} " <>
        "lag_ms=#{MeiliActivation.lag_ms(activated, target)} " <>
        "age_ms=#{MeiliActivation.age_ms(activated, System.os_time(:millisecond))} " <>
        "threshold_ms=#{activation_lag_threshold_ms()}"
    )
  end

  defp log_activation_phase(_action, _target, _hosts), do: :ok

  @doc """
  Observe-only activation status for `/drift` (no dispatch): the per-host states,
  the target hwm, and what `next_action/2` *would* do this tick. `[]`/`nil` while
  dark so it costs no RPCs until the cutover wires `serving_targets`.
  """
  @spec activation_status((String.t(), atom(), list(), timeout() -> term()), (String.t() ->
                                                                                boolean())) ::
          map()
  def activation_status(rpc_fun \\ &rpc/4, ready_fun \\ &meili_ready_http?/1) do
    case serving_targets() do
      [] ->
        %{enabled: activation_enabled?(), target: nil, hosts: [], next: :converged}

      targets ->
        hosts = Enum.map(targets, &activation_state(&1, rpc_fun, ready_fun))
        target = activation_target(hosts)

        %{
          enabled: activation_enabled?(),
          target: target,
          hosts: hosts,
          next:
            MeiliActivation.next_action(
              hosts,
              target,
              activation_lag_threshold_ms(),
              System.os_time(:millisecond)
            )
        }
    end
  end

  @doc """
  The serving hosts whose own Meili is deliberately OUT of the search pool: their
  `meili-local` is in HAProxy maintenance. That is what an activation roll's
  `gate_out` and a manual re-seed (`meili_pool_out`) both set, so a stopped or
  restarting `meilisearch.service` on such a host is planned work, not an outage
  — the monitoring rules soften it to an info finding instead of paging.

  Fails toward LOUD: a host whose pool state cannot be read is not in the set, so
  its alert keeps its normal severity.
  """
  @spec gated_out_hosts((String.t(), atom(), list(), timeout() -> term())) :: MapSet.t(String.t())
  def gated_out_hosts(rpc_fun \\ &rpc/4) do
    for %{server: server} <- serving_targets(),
        pool_state(server, rpc_fun) == :maint,
        into: MapSet.new(),
        do: server
  end

  defp pool_state(server, rpc_fun) do
    rpc_fun.(server, :meili_pool_state, [@meili_local, []], @rpc_state_timeout)
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp activation_state(%{server: server} = target, rpc_fun, ready_fun) do
    # adopted_hwm reads the LIVE clone's origin — it must get the same dataset
    # opts the activation used (live_dataset/live_mountpoint), not just
    # base_dataset. Passing base_dataset alone makes fusebox default
    # live = "#{base}/live" (wrong dataset → origin nil → activated_hwm always
    # nil → the sequencer re-activates the same host forever, B-303).
    rs =
      case rpc_fun.(
             server,
             :meili_replica_state,
             [target_opts(target)],
             @rpc_state_timeout
           ) do
        %{} = s -> s
        {:ok, %{} = s} -> s
        _ -> %{}
      end

    # A host's own meili is the `meili-local` entry in its OWN HAProxy (B-303).
    pool = rpc_fun.(server, :meili_pool_state, [@meili_local, []], @rpc_state_timeout)

    in_pool = pool == :up

    %{
      server: server,
      received_hwm: Map.get(rs, :received_hwm),
      activated_hwm: Map.get(rs, :adopted_hwm),
      in_pool: in_pool,
      # B-1958: readiness only gates the return of an OUT-of-pool host, so only
      # ask about its prewarm then (no extra RPC for in-pool hosts every tick).
      ready: ready_fun.(server) and (in_pool or warm_settled?(warm_status(server, rpc_fun)))
    }
  end

  @doc """
  B-1958: the cap on how long a freshly activated host is held out of the pool
  waiting for its page-cache prewarm (`Fusebox.MeiliWarm`). Past it the host
  returns warm or not: the peer is carrying the whole site meanwhile.
  """
  @spec warm_max_ms() :: non_neg_integer()
  def warm_max_ms, do: cfg(:warm_max_ms, to_timeout(minute: 15))

  @doc """
  B-1958 pure gate: may a host whose Meili is up return to the pool, given its
  fusebox `meili_warm_status`? Yes unless the prewarm is `:running` and has run
  for less than `warm_max_ms`. Anything else (done, failed, never ran, an older
  fusebox without the RPC, an unreadable reply) is settled: warming is an
  optimisation and never keeps a host out of serving.
  """
  @spec warm_settled?(term(), integer(), non_neg_integer()) :: boolean()
  def warm_settled?(warm, now_s \\ System.os_time(:second), max_ms \\ warm_max_ms())

  def warm_settled?(%{state: :running, status: %{"state" => "running", "started_at" => started}}, now_s, max_ms)
      when is_integer(started) do
    over? = (now_s - started) * 1000 >= max_ms

    if over?,
      do:
        Logger.warning(
          "MeiliReplication.activate: prewarm still running after #{div(max_ms, 60_000)} min — returning the host anyway (B-1958)"
        )

    over?
  end

  # Running, but the status file is not yet this run's (the helper rewrites it
  # within milliseconds of starting): the first instant of a run, wait a tick.
  # A helper that hangs before writing is bounded by the unit's RuntimeMaxSec.
  def warm_settled?(%{state: :running}, _now_s, _max_ms), do: false
  def warm_settled?(_warm, _now_s, _max_ms), do: true

  @doc """
  B-1958: one line per return describing how warm the host came back: the pread
  pass and the query-replay passes (p95 per pass) from the helper's status.
  Public and pure on the status map, for tests.
  """
  @spec warm_summary(term()) :: String.t()
  def warm_summary(%{state: state, status: %{} = st}) do
    replay = st["replay"] || %{}
    p95s = Enum.map_join(replay["passes"] || [], "→", &"#{&1["p95"]}")

    "state=#{state} read_bytes=#{st["read_bytes"] || 0} pread_s=#{st["secs"] || "-"} " <>
      "replay=#{replay["outcome"] || "none"} passes_p95_ms=[#{p95s}] total_s=#{st["total_secs"] || "-"}"
  end

  def warm_summary(other), do: "state=unknown (#{inspect(other)})"

  # B-2213: a return forced by the warm cap (or after a failed prewarm) used to be
  # silent. Best-effort: the return itself must never depend on the alert path.
  defp report_cold_return(server, warm) do
    case OpsCenter.Monitoring.Rules.MeiliWarmCold.finding(server, warm, warm_max_ms()) do
      nil -> :ok
      finding -> OpsCenter.Monitoring.AlertManager.submit_findings([finding])
    end
  rescue
    e -> Logger.warning("MeiliReplication: cold-return alert failed: #{Exception.message(e)}")
  end

  defp log_warm_outcome(server, warm) do
    Logger.info("meili_warm server=#{server} #{warm_summary(warm)}")
  end

  defp warm_status(server, rpc_fun) do
    rpc_fun.(server, :meili_warm_status, [], @rpc_state_timeout)
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  # The set to drive live = the newest hwm any serving host has received (hwms are
  # sortable). A host that hasn't received it is simply skipped by the sequencer.
  defp activation_target(hosts) do
    case hosts |> Enum.map(& &1.received_hwm) |> Enum.reject(&is_nil/1) do
      [] -> nil
      hwms -> Enum.max(hwms)
    end
  end

  # The hwm a primitive acts on. Only `:activate` uses it, and it clones what the
  # host ITSELF has received, never the fleet target: the target is the newest hwm
  # ANY host holds, so while a ship is still landing on this host it names a
  # snapshot the host does not have. Activating it then fails `missing_snapshot`
  # every tick with the host held out of the pool (a serving host, 2026-10-13
  # 05:26–05:44Z: 16 min of failed activates, search on one host). The sequencer
  # already decides on `received_hwm` (`MeiliActivation.drive_out/4`, B-307);
  # this keeps the executor on the same goal.
  @doc false
  def dispatch_hwm({:activate, server}, hosts, target) do
    case Enum.find(hosts, &(&1.server == server)) do
      %{received_hwm: received} when is_binary(received) -> received
      _ -> target
    end
  end

  def dispatch_hwm(_action, _hosts, target), do: target

  defp apply_activation(:converged, _target, _rpc_fun, _cancel_fun), do: :converged
  defp apply_activation({:wait, reason}, _target, _rpc_fun, _cancel_fun), do: {:wait, reason}

  # `gate_out`/`return` are fleet-wide: every serving host's HAProxy carries both
  # meili servers, so a host is only truly out of the search pool when it is set
  # `maint` on ALL of them.
  defp apply_activation({:gate_out, server}, _target, rpc_fun, _cancel_fun) do
    fleet_pool(server, :meili_pool_out, rpc_fun)
    {:gated_out, server}
  end

  defp apply_activation({:return, server}, _target, rpc_fun, _cancel_fun) do
    warm = warm_status(server, rpc_fun)
    log_warm_outcome(server, warm)
    report_cold_return(server, warm)
    fleet_pool(server, :meili_pool_in, rpc_fun)
    {:returned, server}
  end

  defp apply_activation({:activate, server}, target, rpc_fun, cancel_fun) do
    opts = activate_opts(server)
    result = rpc_fun.(server, :meili_activate, [target, opts], @rpc_activate_timeout)

    # B-3420: a FORCED ship snapshots the builder's LIVE dataset, so the clone
    # carries the builder's enqueued/processing task queue. On activation the
    # serving node's scheduler picks that queue up and re-indexes the same 60M
    # batch the builder is already indexing (7-8 stolen cores, load 22 vs 4.5,
    # and the batch restarting from zero on every roll). A serving node must be
    # a reader, so cancel the inherited non-terminal tasks as soon as the clone
    # is live. Best-effort: a cancellation failure is logged but never blocks
    # the roll — the next activation re-clones from a newer snapshot anyway.
    with {:ok, _} <- result do
      log_inherited_cancel(server, cancel_fun.(server))
    end

    {:activated, server, result}
  end

  # `verify` is a no-op dispatch — readiness is re-observed next tick; once the
  # just-restarted host reports ready, `next_action` returns `{:return, …}`.
  defp apply_activation({:verify, server}, _target, _rpc_fun, _cancel_fun), do: {:verifying, server}

  defp log_inherited_cancel(server, :ok), do: Logger.info("meili_cancel_inherited server=#{server} result=ok")

  defp log_inherited_cancel(server, {:error, reason}),
    do: Logger.warning("meili_cancel_inherited server=#{server} result=error reason=#{inspect(reason)}")

  @doc """
  B-3420: cancel Meili's inherited non-terminal tasks on a serving host after a
  snapshot-activation. `POST /tasks/cancel?statuses=enqueued,processing` — the
  same primitive the 2026-06-07 incident used to drain a wedged ingest.

  `post_fun.(url, headers)` is injectable for tests and defaults to `Req.post/2`
  against the host's fc-bridge IP. Never raises; returns `:ok` on any 2xx and
  `{:error, reason}` otherwise.

  Note on B-297: a cancellation is itself a task, so it can nudge the served
  node's task-uid watermark past the builder's. That is the same local-uid
  divergence B-460 already handles with the staleness override, and the ZFS
  `received_hwm`/`adopted_hwm` watermarks are untouched — this call only posts
  to Meili's task API.
  """
  @spec cancel_inherited_tasks(String.t(), (String.t(), [{String.t(), String.t()}] -> term())) ::
          :ok | {:error, term()}
  def cancel_inherited_tasks(server, post_fun \\ &meili_cancel_post/2) when is_binary(server) do
    master_key = Application.get_env(:ops_center, :meilisearch_master_key)

    headers =
      if is_binary(master_key) and master_key != "",
        do: [{"authorization", "Bearer #{master_key}"}],
        else: []

    ip = FirecrackerManager.fc_bridge_ip(server)
    url = "http://#{ip}:#{@container_port}/tasks/cancel?statuses=enqueued,processing"

    case post_fun.(url, headers) do
      {:ok, %{status: status}} when status >= 200 and status < 300 -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:http, status, body}}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected, other}}
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  defp meili_cancel_post(url, headers) do
    Req.post(url, headers: headers, receive_timeout: 10_000, connect_options: [timeout: 5_000])
  end

  # Gate a meili server in/out across every serving host's HAProxy. The
  # `be_meilisearch` backend names its members RELATIVE to each host: a host's own
  # meili is `meili-local`, the other host's is `meili-peer` (B-303 — the old fixed
  # `s<N>` label matched nothing → the pool ops silently no-op'd). So to gate
  # `server` out, set `meili-local` maint on `server`'s HAProxy and `meili-peer`
  # maint on every other serving host's.
  defp fleet_pool(server, fun, rpc_fun) do
    Enum.each(serving_targets(), fn %{server: h} ->
      rpc_fun.(h, fun, [meili_label(server, h), []], @rpc_state_timeout)
    end)

    :ok
  end

  defp meili_label(target_server, on_host), do: if(on_host == target_server, do: @meili_local, else: @meili_peer)

  defp activate_opts(server) do
    case Enum.find(serving_targets(), &(&1.server == server)) do
      nil -> []
      t -> target_opts(t)
    end
  end

  # The dataset opts for a serving target — the SAME set used for both the
  # `meili_activate` clone and the `meili_replica_state` read-back, so the
  # adopted-hwm query hits the live dataset the activation actually wrote.
  defp target_opts(target),
    do: target |> Map.take([:base_dataset, :live_dataset, :live_mountpoint, :unit]) |> Map.to_list()

  # Readiness of a host's local Meili: up + answering. (Shard-presence + a smoke
  # query are a planned refinement — B-280 acceptance #3; health gates re-entry today.)
  defp meili_ready_http?(server) do
    ip = FirecrackerManager.fc_bridge_ip(server)
    url = "http://#{ip}:#{@container_port}/health"

    case Req.get(url, receive_timeout: 5_000, connect_options: [timeout: 3_000]) do
      {:ok, %{status: 200, body: %{"status" => "available"}}} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  # --- fusebox RPC ---

  # Route through FirecrackerManager.fusebox_rpc so the per-node Fusebox cookie is
  # set + the dist connection (re)established + retried-once-on-nodedown — the same
  # robust path the reconciler uses. A raw :rpc.call here used ops_center's own
  # cookie on any reconnect → Fusebox "invalid challenge reply" → badrpc, which is
  # what made the meili cadence flaky (the long send drops the link, the reconnect
  # fails the cookie) and raced a stale adopt (2026-06-15).
  defp rpc(server, fun, args, timeout) do
    server
    |> FirecrackerManager.fusebox_node()
    |> FirecrackerManager.fusebox_rpc(@rpc_module, fun, args, timeout)
  end

  defp cfg(key, default), do: Keyword.get(Application.get_env(:ops_center, :meili_replication, []), key, default)
end
