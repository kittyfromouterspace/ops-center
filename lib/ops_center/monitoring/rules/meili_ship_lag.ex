defmodule OpsCenter.Monitoring.Rules.MeiliShipLag do
  @moduledoc """
  A serving host has not RECEIVED anything close to what the builder has built
  (B-860) — the ship half of replication lag, measured as an outcome rather than
  as an error.

  ## The hole this fills

  On 2026-07-31 a compute host's served corpus froze at a 02:42 snapshot and drifted
  5.3 hours behind while a compute host stayed current. Because `be_meilisearch`
  balances across `meili-local` and `meili-peer` on both edges, roughly half of
  example_app's search traffic answered from the stale index — a ~15,000-document
  hole in `trademarks_uprp` alone, with no error anywhere in the app.

  Three Meili rules were watching and none of them owned it:

    * `MeiliActivationLag` measures `received_hwm - adopted_hwm`. On a compute host that
      gap was **exactly zero** the whole time — it had adopted 100% of what it
      received. Structurally blind: the failure was upstream of activation.
    * `MeiliServingStale` measures adopted-corpus AGE, warning at 8 h. The
      incident ran 5.3 h and was fixed by hand before it would have spoken.
    * `MeiliShipFailing` reads the last cycle's per-host send RESULT, so it does
      fire — but only while a cycle is reporting an error. It went `resolved` at
      08:03 with the host still frozen and stayed quiet until the next cycle
      produced a fresh failure. An error-reporting rule cannot describe a
      condition that persists between the errors.

  So the fleet could see "the send errored", "promotion is behind", and "the
  corpus is a day old", but not the plain fact in the middle: *this host is far
  behind and has been for hours*. This rule owns that fact, and owns it whatever
  the cause — a refused send, a skipped target, a transport that never ran, a
  host quietly dropped from `serving_targets`. It needs no error to exist.

  One blind spot (B-3510): lag is measured against the builder's newest CUT.
  When the cycle fails before it cuts a snapshot (a quiesce failure, December
  2026, 46 h), builder and serving hwms stay equal and lag reads zero. That
  case is `MeiliTransportFailing`.

  ## Why the outcome, not the cause

  The 2026-07-31 wedge was self-sustaining in a way an error-shaped signal
  understates. fusebox correctly refused the send for lack of receive headroom
  (`:insufficient_recv_headroom` — the B-767 guard, protecting a host that also
  runs PostgreSQL). The receiver therefore stayed pinned on its old base; the
  builder consequently could not prune that base; and because the builder cuts a
  fresh snapshot roughly every 32 minutes, the bytes required to catch up GREW
  each cycle (115.3 GiB at 07:41 → 125.3 GiB by 08:34). Every cycle made the next
  one harder. Lag is the leading indicator of that spiral and the quantity that
  actually matters to a user typing a search.

  ## Threshold: multiples of the force-ship budget

  `transport_max_staleness_ms` is the budget at which the transport promises to
  FORCE a ship. Thresholds are multiples of it, so retuning the transport retunes
  the alert with it (manifest §4: one writer for the fact "how much staleness is
  acceptable"). Production sets 30 min, giving **warn 2 h, critical 6 h**.

  The budget is emphatically NOT a ceiling on observed lag, and treating it as
  one is the mistake this rule made on its first day in shadow. Forcing a ship
  still costs a cycle, and the builder cuts every ~32 min, so healthy
  steady-state lag oscillates up to roughly one cycle: warning at 1x fired on
  a compute host while it was entirely current. The multiples exist to clear normal
  cadence, which is why they are 4x/12x and not 1x/3x — and why they must be
  re-checked against the LIVE budget rather than the module default if that
  config ever moves.

  Against the incident: a compute host crossed 2 h at ~04:42 and 6 h at ~08:42, so this
  would have spoken about four hours before the manual catch, and while
  `MeiliServingStale` still had nearly three hours to go.

  ## Reads the facts pump, not the transport

  Both halves come from `host_facts` (~60 s fresh), not `IndexReplicaState`
  (15 min): the builder's newest cut is `meili.newest_hwm` on the build host, and
  each serving host's high-water mark is the lifted `meili_recv_newest_hwm` that
  B-833 item 3 added for exactly this reason. No RPC, one query, and it keeps
  working when the transport itself is the thing that is broken — which is
  precisely when `last_ship_results` is least trustworthy.

  ## Scope

  Per serving host (`scope_key` = server name). Notify tier: stale search results
  degrade quality without taking anything down, and the fix is an operator
  investigation. Ships in shadow until graduated.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.ControlPlane.MeiliReplication
  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :converger, action: nil, note: "MeiliReplicationTick transport retries each cycle."}

  # Pump posts every 60s; a host that stopped reporting must not drive an alert
  # off a frozen fact (its silence is FuseboxHostHealth's to raise, not ours).
  @stale_threshold_seconds 300

  # Multiples of `transport_max_staleness_ms`. CALIBRATE AGAINST THE LIVE VALUE,
  # not the code default: production sets 30 min (the module default is 2 h), so
  # these land on **warn 2 h / critical 6 h** — the numbers validated against the
  # 2026-07-31 incident, where a compute host crossed 2 h at 04:42 and 6 h at 08:42.
  #
  # A multiple of 1 is WRONG here and was caught in shadow on the day this
  # shipped. The budget is the point at which the transport promises to FORCE a
  # ship, not a ceiling on observed lag: forcing still takes a cycle, and the
  # builder cuts every ~32 min, so steady-state lag routinely oscillates up to
  # roughly one cycle. Warning at the budget itself fired on a compute host during
  # entirely normal operation (0.5 h behind, mid-cycle).
  @warn_multiple 4
  @crit_multiple 12

  @impl true
  def runbook_path, do: "meili-auto-sync.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2026-08-14 00:00:00Z]

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "A serving host is hours behind the builder's newest Meili snapshot — it is answering " <>
      "searches from a stale corpus, and because HAProxy balances across both serving nodes " <>
      "roughly half of all queries hit it. Check `meili_ship_failing` for an explicit send " <>
      "error on this host, then the build box's transport log " <>
      "(`journalctl -u fusebox | grep MeiliTransport`). The 2026-07-31 signature was " <>
      "`:insufficient_recv_headroom` — fusebox refusing to ENOSPC a host that also runs " <>
      "PostgreSQL (B-767). That guard is correct: free space on the RECEIVER rather than " <>
      "relaxing it. Look for reclaimable orphans under " <>
      "/var/lib/firecracker/artifacts/ before anything else. Note the wedge is " <>
      "self-sustaining — the needed byte count grows every cycle the host stays behind, and " <>
      "the builder cannot prune the base this host is pinned on, so its snapshot usage climbs " <>
      "too. Runbook: meili-auto-sync.md."
  end

  @impl true
  def evaluate do
    case safe_read(HostFact) do
      {:ok, rows} ->
        findings_for(
          rows,
          MeiliReplication.build_server(),
          MeiliReplication.transport_max_staleness_ms(),
          DateTime.utc_now()
        )

      _ ->
        []
    end
  end

  @doc """
  Pure decision core (public for testing).

  One finding per serving host whose `build_newest_hwm - meili_recv_newest_hwm`
  exceeds the staleness budget. A host is treated as a transport target when it
  reports a recv base (`meili_recv_newest_hwm`) — the recv base exists if and
  only if the transport ships there, which is the lowest available truth
  (manifest §1.4) and needs no second list to be kept in sync.

  Quiet by construction when: the build host posts no fact or no `newest_hwm`
  (nothing to be behind of), a fact is stale (the host stopped reporting — a
  different rule's problem), or an hwm is non-numeric (unmeasurable; never guess
  a lag). The build host never reports on itself.
  """
  @spec findings_for([map()], String.t(), non_neg_integer(), DateTime.t()) :: [Finding.t()]
  def findings_for(rows, build_server, budget_ms, now)
      when is_binary(build_server) and is_integer(budget_ms) and budget_ms > 0 do
    fresh = Enum.filter(rows, &fresh?(&1, now))

    case build_hwm(fresh, build_server) do
      {:ok, build_ms} -> Enum.flat_map(fresh, &finding_for(&1, build_ms, build_server, budget_ms))
      :none -> []
    end
  end

  def findings_for(_rows, _build_server, _budget_ms, _now), do: []

  defp finding_for(%{server_name: name}, _build_ms, build_server, _budget) when name == build_server, do: []

  defp finding_for(row, build_ms, build_server, budget_ms) do
    warn_ms = @warn_multiple * budget_ms
    crit_ms = @crit_multiple * budget_ms

    with {:ok, recv_ms} <- parse_hwm(Map.get(row, :meili_recv_newest_hwm)),
         lag_ms when lag_ms > warn_ms <- max(0, build_ms - recv_ms) do
      severity = if lag_ms > crit_ms, do: :critical, else: :warning

      [
        %Finding{
          rule_module: __MODULE__,
          scope_key: row.server_name,
          severity: severity,
          message:
            "Meili ship lag on #{row.server_name}: it has received nothing newer than " <>
              "#{hours(lag_ms)}h behind #{build_server}'s latest build " <>
              "(warning > #{hours(warn_ms)}h, critical > #{hours(crit_ms)}h) — " <>
              "it is serving a stale corpus and HAProxy is still routing to it",
          metadata: %{
            "server" => row.server_name,
            "build_server" => build_server,
            "lag_ms" => lag_ms,
            "lag_hours" => hours(lag_ms),
            "build_newest_hwm" => Integer.to_string(build_ms),
            "received_hwm" => Map.get(row, :meili_recv_newest_hwm),
            "budget_ms" => budget_ms,
            "warn_threshold_ms" => warn_ms,
            "crit_threshold_ms" => crit_ms
          }
        }
      ]
    else
      _ -> []
    end
  end

  defp build_hwm(rows, build_server) do
    with %{} = row <- Enum.find(rows, &(&1.server_name == build_server)),
         %{} = meili <- Map.get(row, :meili),
         {:ok, ms} <- parse_hwm(meili["newest_hwm"] || meili[:newest_hwm]) do
      {:ok, ms}
    else
      _ -> :none
    end
  end

  defp parse_hwm(hwm) when is_binary(hwm) do
    case Integer.parse(hwm) do
      {ms, ""} -> {:ok, ms}
      _ -> :skip
    end
  end

  defp parse_hwm(_), do: :skip

  defp fresh?(%{collected_at: %DateTime{} = ts}, now), do: DateTime.diff(now, ts, :second) < @stale_threshold_seconds

  defp fresh?(_, _), do: false

  defp hours(ms), do: Float.round(ms / 3_600_000, 1)
end
