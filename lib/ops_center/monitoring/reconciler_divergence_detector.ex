defmodule OpsCenter.Monitoring.ReconcilerDivergenceDetector do
  @moduledoc """
  Detects persistent disagreement between the reactive Loop and the
  Oban ShadowRun reconciler paths.

  Subscribes to `[:ops_center, :reconciler, :decided]` telemetry events
  from both sources (`:loop` and `:shadow_run`). Tracks the latest
  decision per (project_id, server_id, source). If the two sources
  disagree on a pair's decision for more than 2 minutes, it fires a
  finding.

  Manifest §5.1 #14: "Either one converging is sufficient; divergence
  between them is itself an alert."
  """

  use GenServer

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Monitoring.AlertManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.ReconcilerDivergence

  require Ash.Query
  require Logger

  @disagreement_threshold_ms 120_000
  @check_interval_ms 30_000

  # B-368: a (project, server) pair is legitimately divergent while a swap is
  # in flight — the reactive Loop and the cron ShadowRun sample the moving
  # transition at different instants, so they compute different decisions
  # (`:swap_reap_old` vs `:converged`, etc.) for the whole swap window. That is
  # expected sampling skew, NOT the manifest §5.1 #14 *persistent* disagreement
  # on a stable state. Swaps routinely outlast the 2-min disagreement threshold,
  # so without this the detector page-fired on essentially every multi-minute
  # deploy (16 of 80 recent alert-events — the single largest, and page-tier).
  # Suppress the pair while it has an open SwapAttempt, or one that ended within
  # this grace — the same in-swap deflection SchemaMigrationsLagging (B-103) and
  # BootTokenStuck (B-132) already use.
  @swap_grace_ms 300_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    :telemetry.attach(
      {__MODULE__, :reconciler_decided},
      [:ops_center, :reconciler, :decided],
      &handle_telemetry/4,
      nil
    )

    timer = Process.send_after(self(), :check_divergence, @check_interval_ms)

    {:ok,
     %{
       # %{{project_id, server_id} => %{loop: {decision, swap_phase, at}, shadow_run: {decision, swap_phase, at}}}
       decisions: %{},
       # %{{project_id, server_id} => first_disagreement_at}
       disagreements: %{},
       # Set of keys for which we've already fired a finding (avoid spam)
       alerted: MapSet.new(),
       started_at: DateTime.utc_now(),
       timer: timer
     }}
  end

  @impl true
  def terminate(_reason, _state) do
    :telemetry.detach({__MODULE__, :reconciler_decided})
    :ok
  end

  @impl true
  def handle_info(:check_divergence, state) do
    now = DateTime.utc_now()

    # B-368: pairs mid-swap (or within the post-swap grace) are expected to
    # diverge transiently — exclude them so the detector only ever fires on a
    # genuine steady-state §5.1 #14 disagreement, never on deploy churn.
    swapping = swapping_pairs(now)

    {new_disagreements, alerted, findings} =
      state.decisions
      |> Map.keys()
      |> Enum.reduce({state.disagreements, state.alerted, []}, fn key, acc ->
        classify_pair(key, Map.get(state.decisions, key), MapSet.member?(swapping, key), now, acc)
      end)

    if findings != [] do
      AlertManager.submit_findings(findings)
    end

    # Resolve any active divergence alert whose pair currently agrees. This is
    # the sole resolution path for this push-only detector (findings are
    # submitted out-of-band via dispatch_findings, which never resolves), and
    # it also clears findings orphaned across a detector restart: in-memory
    # `alerted`/`disagreements` reset on boot, so without this sweep a resolved
    # disagreement leaks a permanently-active warning. Only observed-and-agreeing
    # pairs are passed, so a pair we have no current data on is never touched.
    OpsCenter.Monitoring.resolve_scoped(
      ReconcilerDivergence,
      agreeing_keys(state.decisions)
    )

    if warmed_up?(Map.get(state, :started_at), now) do
      OpsCenter.Monitoring.resolve_scoped(
        ReconcilerDivergence,
        vanished_keys(open_divergence_keys(), state.decisions)
      )
    end

    timer = Process.send_after(self(), :check_divergence, @check_interval_ms)
    {:noreply, %{state | disagreements: new_disagreements, alerted: alerted, timer: timer}}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  defp handle_telemetry([:ops_center, :reconciler, :decided], _measurements, metadata, _) do
    GenServer.cast(__MODULE__, {:decision, metadata})
  end

  @impl true
  def handle_cast({:decision, metadata}, state) do
    source = Map.get(metadata, :source)
    project_id = Map.get(metadata, :project_id)
    server_id = Map.get(metadata, :server_id)
    decision = Map.get(metadata, :decision)
    swap_phase = Map.get(metadata, :swap_phase)

    if source in [:loop, :shadow_run] && project_id && server_id do
      key = {project_id, server_id}
      now = DateTime.utc_now()

      pair =
        state.decisions
        |> Map.get(key, %{})
        |> Map.put(source, {decision, swap_phase, now})

      {:noreply, %{state | decisions: Map.put(state.decisions, key, pair)}}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_cast(_msg, state) do
    {:noreply, state}
  end

  # Pure per-pair classification (testable without DB/telemetry). `swapping?`
  # is whether this pair is mid-swap. Returns the updated
  # `{disagreements, alerted, findings}` accumulator.
  @doc false
  def classify_pair(key, pair, swapping?, now, {disagreements, alerted, acc}) do
    loop_dec = pair && pair[:loop]
    shadow_dec = pair && pair[:shadow_run]

    if loop_dec && shadow_dec do
      {loop_decision, _loop_swap, _loop_at} = loop_dec
      {shadow_decision, _shadow_swap, _shadow_at} = shadow_dec

      cond do
        loop_decision == shadow_decision ->
          # Agreement — clear tracking.
          {Map.delete(disagreements, key), MapSet.delete(alerted, key), acc}

        swapping? ->
          # B-368: a swap is in flight (or just ended) for this pair — the
          # divergence is transitional sampling skew, not a real fault. Reset
          # the disagreement clock so it only starts counting once the pair is
          # in a stable, non-swapping state; never fire/keep an alert.
          {Map.delete(disagreements, key), MapSet.delete(alerted, key), acc}

        rolling_gate_hold?(loop_decision) ->
          # B-1063: the pair is being HELD by the rolling gate, and only the
          # Loop has that gate. So this is not two paths reading one state
          # differently — it is two paths computing different things, correctly,
          # because `Reconciler.Loop.apply_rolling_gate/2` has no counterpart in
          # the Oban ShadowRun. For the whole of any rolling deploy the loop says
          # "hold, an earlier replica has not converged" and the shadow says the
          # ungated `:swap_start_new` / `:apply_config`.
          #
          # B-368's deflection cannot catch this: the gated pair has no swap of
          # its own to look up — the swap belongs to the PEER it is waiting for.
          # Three page-tier alerts fired in two hours on 2026-08-11 through that
          # gap, all self-clearing in 20-90 s on a healthy fleet, which is M11's
          # "let the reconciler page itself for things it's about to fix".
          #
          # Deflected the same way as an in-flight swap: reset the clock, never
          # fire. A genuine steady-state disagreement (`loop=no_intent` vs
          # `shadow=swap_start_new`) is untouched.
          {Map.delete(disagreements, key), MapSet.delete(alerted, key), acc}

        true ->
          do_disagreement(key, loop_decision, shadow_decision, now, disagreements, alerted, acc)
      end
    else
      {disagreements, alerted, acc}
    end
  end

  # B-1063: decisions that exist ONLY because the Loop applied a hold the
  # ShadowRun does not model. `:await_rolling_peer` is unambiguous — its only
  # producer is `apply_rolling_gate/2` (loop.ex), and its presence is a positive
  # statement that the loop is deliberately waiting on a peer's swap.
  #
  # Deliberately a whitelist of one rather than "anything starting with await_":
  # the other `:await_*` decisions (`:await_artifact`, `:await_heartbeat`,
  # `:await_deploy_settle`) ARE computed by both paths, so a persistent
  # disagreement about one of them is a real signal and must keep firing.
  #
  # `:await_unplace_safe` is the same shape: only `Loop.apply_unplace_guard/4`
  # produces it, holding an off-desired-set replica until a desired-set replica
  # serves. The ShadowRun has no unplace guard, so the pair "diverged" for as
  # long as the hold lasted — one alert sat active from 2026-10-10 to 10-21
  # (`loop=await_unplace_safe shadow=converged`) describing no disagreement at all.
  @loop_only_holds [:await_rolling_peer, :await_unplace_safe]

  defp rolling_gate_hold?(decision), do: decision in @loop_only_holds

  # The disagreement accounting for a stable (non-swapping) pair: accrue time
  # since first disagreement and fire once past the threshold (once per key).
  defp do_disagreement(key, loop_decision, shadow_decision, now, disagreements, alerted, acc) do
    disagreement_start = Map.get(disagreements, key) || now
    ms_since = DateTime.diff(now, disagreement_start, :millisecond)

    if ms_since > @disagreement_threshold_ms and not MapSet.member?(alerted, key) do
      Logger.warning(
        "ReconcilerDivergenceDetector: loop/shadow disagreement on #{inspect(key)} for #{div(ms_since, 1000)}s: loop=#{loop_decision} shadow=#{shadow_decision}"
      )

      finding = %Finding{
        rule_module: ReconcilerDivergence,
        scope_key: key,
        severity: :warning,
        message:
          "Reconciler Loop and ShadowRun disagree on #{inspect(key)} for #{div(ms_since, 1000)}s: loop=#{loop_decision} shadow=#{shadow_decision}",
        metadata: %{
          "project_id" => elem(key, 0),
          "server_id" => elem(key, 1),
          "loop_decision" => loop_decision,
          "shadow_decision" => shadow_decision,
          "disagreement_seconds" => div(ms_since, 1000)
        }
      }

      {Map.put(disagreements, key, disagreement_start), MapSet.put(alerted, key), [finding | acc]}
    else
      {Map.put(disagreements, key, disagreement_start), alerted, acc}
    end
  end

  # B-368: {project_id, server_id} pairs whose VM is mid-swap — an open
  # SwapAttempt, or one that ended within @swap_grace_ms. Matches the detector's
  # own decision key shape exactly (SwapAttempt carries project_id + server_id),
  # so no name mapping is needed. Fail-open: any read error returns the empty set
  # (degrade to the pre-B-368 fire-on-divergence behaviour, never freeze).
  defp swapping_pairs(now) do
    cutoff = DateTime.add(now, -@swap_grace_ms, :millisecond)

    SwapAttempt
    |> Ash.Query.filter(is_nil(ended_at) or ended_at > ^cutoff)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, attempts} -> MapSet.new(attempts, &{&1.project_id, &1.server_id})
      _ -> MapSet.new()
    end
  rescue
    e ->
      Logger.warning("ReconcilerDivergenceDetector.swapping_pairs failed: #{Exception.message(e)}")

      MapSet.new()
  end

  # Resolving by agreement needs a fresh decision from both paths, so a pair that
  # stops existing (an unplaced replica, a deleted project) never agrees again
  # and its alert stays open forever: build_agent/a build host was unplaced
  # 2026-10-10 13:19 and its divergence alert was still active on 10-21. Once
  # both paths have had time to report everything that exists (the ShadowRun
  # cron is every minute), an open alert whose pair nobody decides on any more
  # describes nothing, so it is resolved. The warm-up stops a restart (empty
  # in-memory state) from reading as "every pair vanished".
  @warm_up_ms 600_000

  @doc false
  def warmed_up?(%DateTime{} = started_at, now), do: DateTime.diff(now, started_at, :millisecond) >= @warm_up_ms

  def warmed_up?(_, _now), do: false

  @doc """
  Open divergence alerts whose pair has no decision from either path (pure).
  """
  def vanished_keys(open_keys, decisions), do: Enum.reject(open_keys, &Map.has_key?(decisions, &1))

  defp open_divergence_keys do
    case Alert.open(authorize?: false) do
      {:ok, alerts} ->
        for %{
              alert_type: :reconciler_divergence,
              metadata: %{"project_id" => p, "server_id" => s}
            } <- alerts,
            is_binary(p) and is_binary(s),
            do: {p, s}

      _ ->
        []
    end
  rescue
    _ -> []
  end

  # Keys for which BOTH sources have reported and currently agree. These are
  # safe to resolve: a dead VM never produces a fresh matching decision, and a
  # pair we haven't observed from both sources this lifetime is excluded.
  @doc false
  def agreeing_keys(decisions) do
    decisions
    |> Enum.filter(fn {_key, pair} ->
      case {pair[:loop], pair[:shadow_run]} do
        # A loop-only hold is deflected in `classify_pair/5`, so it must also
        # count here — otherwise an alert raised before the deflection existed
        # (or across a deploy) can never be resolved by this sweep.
        {{loop_decision, _, _}, {shadow_decision, _, _}} ->
          loop_decision == shadow_decision or rolling_gate_hold?(loop_decision)

        _ ->
          false
      end
    end)
    |> Enum.map(fn {key, _pair} -> key end)
  end
end
