defmodule OpsCenter.ControlPlane.MeiliActivation do
  @moduledoc """
  B-280: the **rolling restart-import activation** sequencer for the sharded
  serving pair (epic [[B-267]]).

  A Meili `data.ms` is imported **at startup**, not hot-loaded — so activating a
  freshly-received shard set ([[B-279]] delivered it into each serving host's
  recv-**base**) means **restarting that host's Meili**, during which its search
  is down. With two serving hosts the activation must **roll one host at a time**
  so the peer keeps serving (decision doc §5.2 — the reason two serving instances
  is the right number).

  This module is **pure** on purpose, like `OpsCenter.ControlPlane.MeiliBaseLifecycle`.
  The disruptive bytes-and-restart work happens via fusebox primitives, but
  *deciding the single next step without ever taking both serving hosts down at
  once* is the load-bearing safety logic — so it lives here as side-effect-free
  functions, exhaustively unit-tested with no live Meili in the loop.

  ## The invariant this exists to protect

  **Never have more than one serving host out of the search pool at a time, and
  never gate a host out unless a peer is still serving.** Violating it = a search
  outage, the one thing the whole topology is designed to avoid. `next_action/2`
  encodes the roll; `at_most_one_out?/1` is the defensive re-check the live
  controller asserts before it issues a disruptive primitive.

  ## The roll (one action per controller tick)

  Given the `target` hwm (the newest received set the operator wants live) and the
  per-host state, `next_action/2` returns the single next step:

    * `{:gate_out, server}` — pull a host needing activation out of the search
      pool (HAProxy hold-out) so its restart is invisible. Only when a peer is
      still serving.
    * `{:activate, server}` — promote the recv-base + restart Meili to import the
      new `data.ms` (the out-of-pool host).
    * `{:verify, server}` — re-check readiness (Meili up + expected shards + smoke
      query) of the just-restarted host.
    * `{:return, server}` — the host is activated + ready → return it to the pool
      (with `MEILISEARCH_SERVE_FROM_SHARDS=true`, B-277).
    * `:converged` — every host serves `target` and is in the pool.
    * `{:wait, reason}` — can't safely proceed this tick (e.g. a host needs
      activation but no peer is serving, or it hasn't received `target` yet).

  A host already out of the pool is *always* driven to completion first (activate
  → verify → return) before any other host is touched — that is what keeps the
  roll strictly one-at-a-time even across controller restarts (the decision is a
  pure function of observed state, so a crashed-mid-roll controller resumes
  correctly).
  """

  @typedoc "A monotonic snapshot id (the hwm). See `OpsCenter.ControlPlane.MeiliReplication.new_hwm/0`."
  @type hwm :: String.t()

  @typedoc """
  One serving host's observed activation state (read fresh each tick, never
  assumed):

    * `:server` — the host name.
    * `:received_hwm` — newest hwm received into its recv-base ([[B-279]]); `nil`
      if it has never received one. A host can only activate an hwm it has.
    * `:activated_hwm` — the hwm its live Meili is currently serving; `nil` if
      pre-cutover (single-index) or unknown.
    * `:in_pool` — whether it is in the HAProxy search rotation (serving).
    * `:ready` — the post-restart readiness check (Meili up + expected shards +
      smoke query). Meaningful while out of the pool; a host in the pool is
      serving by definition.
  """
  @type host_state :: %{
          server: String.t(),
          received_hwm: hwm | nil,
          activated_hwm: hwm | nil,
          in_pool: boolean,
          ready: boolean
        }

  @type action ::
          {:gate_out | :activate | :verify | :return, String.t()}
          | :converged
          | {:wait, atom | {:awaiting_transport, String.t()}}

  @doc """
  Decide the single next activation step for this tick. Pure — a function of the
  observed host states + the `target` hwm. Idempotent: re-running it on an
  unchanged world returns the same action (the controller applies one primitive,
  then re-observes next tick).

  The `/2` form is `next_action/3` with a zero threshold — exact-equality
  behaviour (any activation lag rolls). Prefer `/3` in the live controller so a
  target that advances every ship doesn't force a re-clone every tick (B-307).

  `target` is `nil` until there is a set to activate (→ `:converged`, nothing to
  do). Hosts are processed deterministically (sorted by server name) so the roll
  order is stable and testable.
  """
  @spec next_action([host_state], hwm | nil) :: action
  def next_action(hosts, target), do: next_action(hosts, target, 0)

  @doc """
  B-307: threshold-gated rolling activation. `threshold_ms` is the activation-lag
  hysteresis (hwm units — epoch-ms for real hwms): a host whose live index is
  within `threshold_ms` of `target` is treated as **converged** (no disruptive
  roll). This decouples activation-roll frequency from ship frequency — under a
  target that advances faster than the threshold, a host rolls at most once per
  `> threshold` drift instead of re-cloning every tick (the pre-B-307 thrash,
  where `activated != target` was true for the whole gap between ships). A never-
  activated host, or one more than `threshold_ms` behind, still rolls.
  `threshold_ms == 0` is the exact-equality behaviour.
  """
  @spec next_action([host_state], hwm | nil, non_neg_integer()) :: action
  def next_action(hosts, target, threshold), do: next_action(hosts, target, threshold, nil)

  @doc """
  B-1959: `next_action/3` plus a **wall-clock** staleness criterion. `now_ms` is
  the current epoch-ms (`nil` = hwm-difference only, i.e. `next_action/3`).

  With `now_ms` a host also needs activation when the set it serves is more than
  `threshold_ms` old by the clock and something newer has been received, even if
  the newest received set is within `threshold_ms` of it. The hwm difference
  alone can deadlock once the threshold is long (hours): a receive refused for
  space (B-767 headroom) freezes `received_hwm` short of the threshold, the host
  never rolls, so the clone keeps pinning the old base whose divergence is what
  the refusal was about, and every later ship is refused too. Rolling onto what
  has landed releases the old base, and the next ship fits. Since the clock age
  of a served set is never less than its hwm lag, this only ever rolls *sooner*.
  """
  @spec next_action([host_state], hwm | nil, non_neg_integer(), integer() | nil) :: action
  def next_action(_hosts, nil, _threshold, _now_ms), do: :converged

  def next_action(hosts, target, threshold, now_ms)
      when is_list(hosts) and is_binary(target) and is_integer(threshold) and (is_integer(now_ms) or is_nil(now_ms)) do
    hosts = Enum.sort_by(hosts, & &1.server)

    case Enum.find(hosts, &(&1.in_pool == false)) do
      # A host is mid-roll (out of the pool). Drive ONLY it to completion before
      # touching any peer — this is what keeps the roll one-at-a-time.
      %{} = out ->
        drive_out(out, target, threshold, now_ms)

      # All hosts in the pool. Start the MOST-BEHIND host that needs activation, but
      # only if a peer remains serving (zero-downtime).
      nil ->
        case most_behind(hosts, target, threshold, now_ms) do
          # No host needs a roll (each is within `threshold` of target). That is
          # convergence ONLY if every host has actually RECEIVED target; a host
          # still behind on transport (`received != target`) is surfaced as an
          # awaiting-transport wait, never hidden as `:converged` — B-452: a compute host
          # sat 2 deltas behind for ~4 days while this reported `:converged` every
          # tick. Keyed on `received_hwm` (transport lag), NOT `activated_hwm`, so a
          # host whose activation is merely within `threshold` of target is
          # correctly `:converged`, not falsely flagged as lagging.
          nil ->
            case Enum.find(hosts, &(&1.received_hwm != target)) do
              nil -> :converged
              behind -> {:wait, {:awaiting_transport, behind.server}}
            end

          next ->
            if any_serving_peer?(hosts, next.server),
              do: {:gate_out, next.server},
              else: {:wait, :no_serving_peer}
        end
    end
  end

  # Among hosts that need activation, pick the one serving the OLDEST set — the
  # lowest `activated_hwm` (a host that never activated, `nil`, is maximally behind
  # and rolls first). Ties break on server name for a stable, testable order.
  #
  # Why most-behind, not first-by-name: the build hwm advances every transport tick
  # while a host is actively indexing (e.g. a continuous backfill). A full
  # roll spans several ticks, so by the time the lowest-named host returns, the
  # target has moved and it *immediately* needs activation again — first-by-name
  # then re-picks it forever, starving its peer hours behind (a compute host 594× vs
  # a compute host 23× over 30 h; a compute host's served clone ~5.4 h stale — found 2026-06-21).
  # Most-behind alternates them so neither serving host drifts far from the other.
  defp most_behind(hosts, target, threshold, now_ms) do
    hosts
    |> Enum.filter(&needs_activation?(&1, target, threshold, now_ms))
    |> Enum.sort_by(&{&1.activated_hwm || "", &1.server})
    |> List.first()
  end

  # The out-of-pool host: activate → verify → return. Staleness is measured against
  # what THIS host can actually serve — its own `received_hwm` (B-307 item #3) —
  # not the global target, so a host a beat behind on receive still completes its
  # roll rather than chasing `missing_snapshot`. Once its live index is within
  # `threshold` of that goal it returns PROMPTLY and does NOT re-activate to chase a
  # target that has since ticked up by < threshold (the pre-B-307 mid-roll chase). A
  # host with nothing received can't be activated — return it rather than strand it
  # out (which would erode the zero-downtime margin for no progress).
  defp drive_out(%{server: s, activated_hwm: activated, received_hwm: received, ready: ready}, target, threshold, now_ms) do
    goal = received || target
    stale? = stale?(activated, goal, threshold, now_ms)

    cond do
      not stale? and ready -> {:return, s}
      not stale? -> {:verify, s}
      received != nil -> {:activate, s}
      true -> {:return, s}
    end
  end

  @doc """
  A host needs activation iff it has *received* `target` into its recv-base but its
  live index is more than `threshold` behind it. A host that hasn't received
  `target` (transport hasn't reached it) is skipped — the controller waits rather
  than activating a set the host doesn't have. The `/2` form uses a zero threshold
  (exact equality). See `next_action/3` for the hysteresis rationale (B-307).
  """
  @spec needs_activation?(host_state, hwm) :: boolean
  def needs_activation?(host, target), do: needs_activation?(host, target, 0)

  @spec needs_activation?(host_state, hwm, non_neg_integer()) :: boolean
  def needs_activation?(host, target, threshold), do: needs_activation?(host, target, threshold, nil)

  @doc """
  `needs_activation?/3` with the B-1959 wall-clock criterion (see `next_action/4`).

  With a clock, the goal is the host's OWN `received_hwm`, not `target`: a host
  whose receive is refused for space never receives `target` (it is the peer's
  newer ship), so keying on `received == target` skipped it forever and the
  clock criterion never fired (a compute host 2026-10-13: received 12:04, served 09:14,
  every ship refused `recv_quota_exhausted` while the 09:14 origin pinned 47 G).
  `drive_out/4` already rolls onto `received`, so gate-out and activate agree.
  """
  @spec needs_activation?(host_state, hwm, non_neg_integer(), integer() | nil) :: boolean
  def needs_activation?(%{received_hwm: received, activated_hwm: activated}, target, threshold, nil),
    do: received == target and stale?(activated, target, threshold, nil)

  def needs_activation?(%{received_hwm: received, activated_hwm: activated}, target, threshold, now_ms) do
    (received == target and stale?(activated, target, threshold, now_ms)) or
      (received != nil and stale?(activated, received, threshold, now_ms))
  end

  # Serving something other than `goal`, and either more than `threshold` behind
  # it in hwm terms or (B-1959, when `now_ms` is given) more than `threshold` old
  # by the clock. Serving `goal` itself is never stale.
  defp stale?(activated, goal, threshold, now_ms) do
    activated != goal and
      (over_threshold?(lag_ms(activated, goal), threshold) or
         (is_integer(now_ms) and over_threshold?(age_ms(activated, now_ms), threshold)))
  end

  @doc """
  B-1959: wall-clock age of a served hwm (epoch-ms) at `now_ms`. Never negative.
  A `nil` or non-numeric hwm is `:infinity`, matching `lag_ms/2`.
  """
  @spec age_ms(hwm | nil, integer()) :: non_neg_integer() | :infinity
  def age_ms(nil, _now_ms), do: :infinity

  def age_ms(hwm, now_ms) when is_integer(now_ms) do
    case Integer.parse(hwm) do
      {h, ""} -> max(0, now_ms - h)
      _ -> :infinity
    end
  end

  @doc """
  Activation lag in hwm units (epoch-ms for real 13-digit hwms): how far
  `activated` trails `goal`. Equal → 0. A `nil` activated (never activated) or a
  non-numeric legacy hwm (predates the ms-epoch naming) → `:infinity` (maximally
  stale, always rolls). Never negative (an activated set ahead of goal → 0).

  Public so the controller can emit it as per-roll telemetry (the data that sizes
  the activation-lag threshold + the transport interval) using the SAME measure
  the sequencer decides on.
  """
  @spec lag_ms(hwm | nil, hwm) :: non_neg_integer() | :infinity
  def lag_ms(activated, goal) do
    cond do
      activated == goal ->
        0

      is_nil(activated) ->
        :infinity

      true ->
        case {Integer.parse(activated), Integer.parse(goal)} do
          {{a, ""}, {g, ""}} -> max(0, g - a)
          _ -> :infinity
        end
    end
  end

  defp over_threshold?(:infinity, _threshold), do: true
  defp over_threshold?(lag, threshold) when is_integer(lag), do: lag > threshold

  # Is some host OTHER than `server` currently serving (in the pool)? The roll may
  # only gate a host out if a peer keeps search up.
  defp any_serving_peer?(hosts, server), do: Enum.any?(hosts, &(&1.server != server and &1.in_pool))

  @doc """
  Defensive invariant the live controller asserts *before* issuing a disruptive
  primitive: at most one serving host is out of the pool. `false` means a bug or a
  race — the controller must abort rather than risk taking the pair down.
  """
  @spec at_most_one_out?([host_state]) :: boolean
  def at_most_one_out?(hosts) do
    Enum.count(hosts, &(&1.in_pool == false)) <= 1
  end

  @doc """
  B-549 recovery: the invariant is already violated — **≥2 serving hosts are
  observed out of the pool** (a deadlock in prod 2026-07-09: both stuck `maint`
  ~29 h because the controller *aborted* here every tick and no other path ever
  returns a host).

  Recovery is a **non-disruptive pool-in of ONE host — never a restart**. With the
  peer also out, an `:activate` (Meili restart) would black out search, the exact
  outage `at_most_one_out?/1` guards; but pooling a host back `in` only *adds* a
  routing target, so it is always safe and breaks the deadlock. The normal
  one-at-a-time roll (`next_action/3`) resumes next tick once at most one host is
  out again.

  Picks the host that best restores serving: prefer a `ready` host (its live Meili
  passed the readiness check), then the freshest live index (highest
  `activated_hwm`), tie-broken by name. Only ever emits `{:return, server}` (or
  `{:wait, :none_out}` if — racily — nothing is actually out). Never `:activate`
  or `:gate_out`.
  """
  @spec recover_over_committed([host_state]) :: {:return, String.t()} | {:wait, :none_out}
  def recover_over_committed(hosts) do
    out = Enum.filter(hosts, &(&1.in_pool == false))

    candidates =
      case Enum.filter(out, & &1.ready) do
        [] -> out
        ready -> ready
      end

    case candidates do
      [] -> {:wait, :none_out}
      _ -> {:return, Enum.max_by(candidates, &{&1.activated_hwm || "", &1.server}).server}
    end
  end
end
