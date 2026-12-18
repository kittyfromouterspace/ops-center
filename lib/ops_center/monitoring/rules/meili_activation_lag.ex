defmodule OpsCenter.Monitoring.Rules.MeiliActivationLag do
  @moduledoc """
  A serving host has RECEIVED a much newer Meili snapshot than it is SERVING
  (B-833).

  The build→serve cadence has two stages: transport ships a snapshot into the
  host's recv-base, then activation promotes it (`zfs destroy -r rpool/meili` +
  `zfs clone rpool/meili_recvbase@<hwm>` + restart). This rule watches the gap
  between them — `received_hwm` minus `adopted_hwm` — which is exactly the
  `lag_ms` the activation controller already computes and gates on
  (`MeiliActivation.lag_ms/2` vs `MeiliReplication.activation_lag_threshold_ms/0`,
  default 10 min).

  That measurement existed, was logged, and nothing alerted on it. On 2026-07-30
  a compute host logged `phase=gate_out … lag_ms=2641780 threshold_ms=600000` — **44
  minutes of lag against a 10-minute threshold** — gated out at 15:48 and
  activated anyway at 15:50, with the transport reporting `:busy`. Bytes had
  landed; promotion was not keeping up. No alert fired, and the thing that DID
  fire was `meilisearch_task_backlog` on the serving hosts, reporting the
  builder's queue carried in through the clone (see that rule's moduledoc).

  ## Why this is separate from `MeiliServingStale` (B-454)

  Same feed, different question, different time scale:

    * `MeiliServingStale` asks **"is what I serve OLD?"** — `adopted_hwm` age
      against the wall clock, warn 8 h / critical 24 h. It catches *starvation*:
      shipping stopped, so nothing new arrived.
    * This rule asks **"have I received something much newer than I serve?"** —
      `received_hwm` minus `adopted_hwm`, minutes scale. It catches *promotion
      failure*: bytes arrived and are sitting unpromoted.

  A host can breach this one while `MeiliServingStale` is silent (received 40 min
  ago, adopted 40 min behind — nowhere near 8 h), which is precisely the
  2026-07-30 case. And it can breach `MeiliServingStale` while this one is silent
  (nothing received at all, so there is no gap to measure) — that is transport's
  problem and `MeiliShipFailing` owns it. Neither subsumes the other; together
  they cover ship-stopped, promote-stopped, and old-corpus.

  ## Thresholds are multiples of the controller's OWN threshold

  The activation controller treats a host within `activation_lag_threshold_ms`
  of target as converged, so lag at or just above that boundary is the NORMAL
  trigger for a roll, not a fault — alerting there would fire on every healthy
  cycle. We warn at 3x that boundary (30 min at the default) and go critical at
  12x (2 h), which is also `transport_max_staleness_ms`, the force-ship budget
  the system promises. Past that budget the B-454/B-460 force path itself is not
  landing.

  Deriving from the live config rather than hardcoding minutes means retuning the
  controller retunes the alert with it (§4: one writer for the fact "how much lag
  is acceptable").

  ## …but the floor is the ship CADENCE (B-1061)

  The section above got the instinct right and the quantity wrong, and the rule
  did precisely what it set out not to do: fire on every healthy cycle.

  `activation_lag_threshold_ms` answers "how far behind before I roll?". The
  floor this rule needs answers a different question — "how far behind is
  impossible without a fault?" — and that is set by how often a snapshot lands.
  A serving host is normally ONE snapshot behind for part of every cycle: it has
  received the newest and is still serving the previous one. With a ~32 min
  cadence and a 30 min warn, being normal was a breach.

  Live proof, 2026-08-11: a compute host fired at 32.0 min lag (gap 1_919_235 ms) while
  a compute host sat at `received_hwm == adopted_hwm`; three hours earlier a compute host had
  fired at 32.0 min (gap 1_920_371 ms) while a compute host was caught up. Two healthy
  hosts taking turns, alerting each turn — a notify-tier rule on course to become
  furniture (B-819) the day it graduated.

  So the warn threshold is floored at `ship_interval_ms + activation_lag_threshold`
  (45 min at defaults): one snapshot behind and rolling is inside the band, two or
  more behind is not. The critical multiple is untouched — 2 h is
  `transport_max_staleness_ms`, a boundary that means something on its own, and it
  stays the backstop for whatever the warn floor is now too generous to catch.

  ## …and both are BANDS above the threshold, not multiples of it (B-1959)

  Multiples were calibrated against a 10-minute threshold. B-1959 raised the
  threshold to 4 h (each activation is a cold start, so roll less often), and
  at 4 h the multiples read warn 12 h / critical 48 h: a promotion failure would
  sit unflagged for half a day. What the rule needs is "how far past the
  controller's own trigger", which does not scale with the trigger:

    * warn = threshold + max(one ship interval, 20 min). One snapshot behind and
      rolling stays inside it (the B-1061 floor); 20 min keeps a tiny cadence
      from collapsing it onto the trigger. 45 min at a 10-min threshold, as before.
    * critical = threshold + `transport_max_staleness_ms` (2 h), the force-ship
      budget: past the trigger by more than the time the transport promises to
      land a ship in.

  ## Reads state, makes no RPCs

  `IndexReplicaState` is refreshed by `MeilisearchSyncCheck` every 15 min and
  already carries `received_hwm` + `adopted_hwm` per serving host. Evaluating
  from those rows costs one query — no fan-out to fusebox on a 1-minute tick.
  The cost is up to ~15 min of detection latency, which is nothing against a
  45-minute warn threshold.

  ## Scope

  Per serving host (`scope_key` = server name). Notify tier — like starvation,
  this gives an operator time and wants investigation, not a page. Ships in
  shadow until graduated.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.ControlPlane.MeiliReplication
  alias OpsCenter.Domain.IndexReplicaState
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :converger, action: nil, note: "MeiliReplicationTick activation promotes landed snapshots each cycle."}

  # B-1959: bands above the controller's activation-lag threshold, not multiples
  # of it (see the moduledoc). The warn band is at least one ship interval
  # (B-1061) and never below this floor.
  @min_warn_band_ms to_timeout(minute: 20)

  @impl true
  def runbook_path, do: "meili-auto-sync.md"

  @impl true
  def route, do: :notify

  # B-1061: the original soak was measuring a mis-calibrated rule, so its clock
  # is restarted rather than allowed to run out two days from now. The recalibrated
  # floor gets a full 30-day shadow window of its own (M3), during which the thing
  # to watch is simple: any fire at all should be a host genuinely more than one
  # snapshot behind, not a host taking its turn in the cycle.
  @impl true
  def shadow_until, do: ~U[2026-09-10 00:00:00Z]

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "A serving host has received a Meili snapshot far newer than the one it is " <>
      "serving — bytes landed, activation is not promoting them. Check " <>
      "`meili_activation phase=…` lines for that host: repeated `gate_out` at a " <>
      "high `lag_ms` means the roll keeps starting and not catching up; " <>
      "`{:wait, {:awaiting_transport, _}}` means it is still receiving. Confirm " <>
      "the recv-base has the snapshot (`zfs list -t snapshot rpool/meili_recvbase`) " <>
      "and that the host is not stuck out of the HAProxy pool. Runbook: " <>
      "meili-auto-sync.md."
  end

  @impl true
  def evaluate do
    case safe_read(IndexReplicaState) do
      {:ok, rows} ->
        findings_for(
          rows,
          MeiliReplication.activation_lag_threshold_ms(),
          MeiliReplication.ship_interval_ms(),
          MeiliReplication.transport_max_staleness_ms()
        )

      _ ->
        []
    end
  end

  @doc """
  The warn floor, in ms: the activation threshold plus one ship interval
  (B-1061), the band never narrower than 20 min (B-1959).

  The ship-interval term is what keeps the healthy steady state quiet: a host
  that is one snapshot behind and rolling has to fit UNDER the floor, and one
  snapshot behind means a lag of about one interval. The 20-min floor keeps a
  hypothetically tiny cadence from collapsing the warn onto the activation
  threshold, where every roll would breach.
  """
  @spec warn_threshold_ms(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def warn_threshold_ms(threshold_ms, ship_interval_ms) do
    threshold_ms + max(ship_interval_ms, @min_warn_band_ms)
  end

  @doc """
  The critical boundary, in ms (B-1959): the activation threshold plus the
  force-ship budget (`transport_max_staleness_ms`), never below the warn floor.
  """
  @spec crit_threshold_ms(non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  def crit_threshold_ms(threshold_ms, ship_interval_ms, budget_ms) do
    max(threshold_ms + budget_ms, warn_threshold_ms(threshold_ms, ship_interval_ms))
  end

  @doc """
  Pure decision core (public for testing).

  One finding per serving host whose received→adopted gap exceeds
  `warn_threshold_ms/2`. Rows without BOTH hwms are skipped: a missing
  `adopted_hwm` is pre-cutover or a feed gap, and a missing `received_hwm` means
  nothing has landed to promote — neither is a promotion failure, and alerting on
  absent data would fire on every fresh deploy.
  """
  @spec findings_for([map()], non_neg_integer(), non_neg_integer(), non_neg_integer()) :: [
          Finding.t()
        ]
  def findings_for(rows, threshold_ms, ship_interval_ms, budget_ms)
      when is_integer(threshold_ms) and threshold_ms > 0 and is_integer(ship_interval_ms) and is_integer(budget_ms) do
    warn_ms = warn_threshold_ms(threshold_ms, ship_interval_ms)
    crit_ms = crit_threshold_ms(threshold_ms, ship_interval_ms, budget_ms)

    for row <- rows,
        row.meili_role == :serving,
        {:ok, lag_ms} <- [lag_ms(row)],
        lag_ms > warn_ms do
      severity = if lag_ms > crit_ms, do: :critical, else: :warning

      %Finding{
        rule_module: __MODULE__,
        scope_key: row.server_name,
        severity: severity,
        message:
          "Meili activation lag on #{row.server_name}: received snapshot is " <>
            "#{minutes(lag_ms)} min newer than the one being served " <>
            "(warning > #{minutes(warn_ms)} min, critical > #{minutes(crit_ms)} min) — " <>
            "bytes landed but activation is not promoting them",
        metadata: %{
          "server" => row.server_name,
          "lag_ms" => lag_ms,
          "lag_minutes" => minutes(lag_ms),
          "received_hwm" => row.received_hwm,
          "adopted_hwm" => row.adopted_hwm,
          "activation_threshold_ms" => threshold_ms,
          "ship_interval_ms" => ship_interval_ms,
          "warn_threshold_ms" => warn_ms,
          "crit_threshold_ms" => crit_ms
        }
      }
    end
  end

  def findings_for(_rows, _threshold, _ship_interval, _budget), do: []

  # Both hwms are ms-epoch strings. A non-numeric one predates that naming; treat
  # it as unmeasurable rather than guessing a lag, so this rule stays silent and
  # MeiliServingStale (which handles the pre-epoch case explicitly) still speaks.
  defp lag_ms(%{received_hwm: recv, adopted_hwm: adopted}) when is_binary(recv) and is_binary(adopted) do
    case {Integer.parse(recv), Integer.parse(adopted)} do
      {{r, ""}, {a, ""}} -> {:ok, max(0, r - a)}
      _ -> :skip
    end
  end

  defp lag_ms(_row), do: :skip

  defp minutes(ms), do: Float.round(ms / 60_000, 1)
end
