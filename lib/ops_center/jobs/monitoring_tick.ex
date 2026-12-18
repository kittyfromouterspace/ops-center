defmodule OpsCenter.Jobs.MonitoringTick do
  @moduledoc """
  Alert dispatch tick. Runs every minute (Oban Cron).

  Calls `OpsCenter.Monitoring.evaluate_all/0` to gather findings from
  every registered rule, then `OpsCenter.Monitoring.dispatch/1` to
  upsert/resolve `Alert` rows. Discord cooldown + recovery logic in
  `Monitoring.dispatch/1` handles dedupe and notification routing.

  Replaces the legacy `OpsCenter.Jobs.AlertChecker` (removed) — the
  symptom-based rules are the authoritative alerting path.

  ## Exclusivity comes from Oban, not from a leader check (B-831)

  Oban Cron INSERTS this job on its peer leader, and Oban guarantees exactly one
  execution of that inserted job cluster-wide. That is the whole invariant:
  **one full evaluate+dispatch per minute**. Whichever node dequeues it does the
  work.

  There used to be an additional `LeaderElection.leader?()` guard in `perform/1`,
  on the premise that "Oban runs this cron only on its peer leader, so the guard
  is that same node by construction". That is true of *insertion* and false of
  *execution* — any node running the `:default` queue can dequeue. When the
  standby won that race the tick returned `:ok` having evaluated nothing, and
  measurement showed it winning most minutes: five of six consecutive ticks
  completed in ~8 ms having done nothing, while one took 4.8 s and did the work.

  So the guard did not add exclusivity (Oban already had it) and did remove
  coverage: every rule ran at an unpredictable fraction of its declared cadence.
  It is gone. Leadership is still read, but only to log, never to veto.

  ## Overall deadline (B-511)

  `evaluate_rules/2` bounds each *rule* (B-447: a 15 s concurrent kill), but the
  tick as a whole had no ceiling. A `dispatch/1` blocked on a saturated DB pool
  — e.g. during a heavy concurrent deploy — wedged the leader's tick `executing`
  indefinitely, holding its `:default` slot until the slow Lifeline rescue; the
  standby then won the cron dequeue race every minute and no-op'd, starving
  dispatch for >10 min and paging `monitoring_dispatch_stale`. `timeout/1` gives
  the whole tick a hard deadline (below the 60 s cadence, above the 15 s rule
  budget): a wedged tick is killed fast, the job is discarded, the slot frees,
  and the next cron tick runs fresh — the deadman + B-491 auto-resolve cover the
  gap. Tune via `config :ops_center, :monitoring_tick_timeout_ms`.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Monitoring

  require Logger

  @default_timeout_ms 45_000

  @impl Oban.Worker
  def timeout(_job) do
    Application.get_env(:ops_center, :monitoring_tick_timeout_ms, @default_timeout_ms)
  end

  @impl Oban.Worker
  def perform(_job) do
    # B-733: run rule evaluation on the isolated control-plane pool (B-011).
    #
    # `MigrationLockStuck` has existed since 2026-06-25 and is exactly the
    # canary for the 2026-07-26 incident — it fires at 180 s of held/waited
    # `LOCK TABLE schema_migrations`, criticals at 600 s or >=4 blocked
    # connections, and that incident had ~39 waiters for ~8 minutes. It never
    # fired, and the write-up recorded "nothing detected this — found by hand
    # in pg_locks".
    #
    # It did not fail to DETECT; it failed to RUN. Every rule query went
    # through the shared Ecto pool, which was the exhausted resource. The
    # detector for the pool pile-up was itself starved by the pile-up.
    #
    # Same shape as B-734's finding about HeartbeatWatchdog, and as B-745's
    # deploy-window dispatch gap. RESIDUAL, deliberately recorded: Oban still
    # needs the shared pool to DEQUEUE this job, so this narrows the window
    # rather than closing it — once dequeued the tick can now complete, but a
    # pool exhausted badly enough to block dequeue still silences monitoring.
    # Genuinely closing it means evaluating from outside this node.
    OpsCenter.ControlPlane.activate_pool()

    # B-831: this used to be gated on `LeaderElection.leader?()`, and that guard
    # was silently discarding most of the fleet's monitoring.
    #
    # The moduledoc's premise — "Oban runs this cron only on its peer leader, so
    # the leader?() guard is that same node by construction" — is true of
    # INSERTION and false of EXECUTION. Cron inserts on the peer leader; any node
    # running the `:default` queue can then dequeue it. When the standby won that
    # race the tick returned `:ok` having evaluated nothing.
    #
    # Measured on the live fleet 2026-07-30, six consecutive minutes of
    # `MonitoringTick`, all `completed` with empty `errors`:
    #
    #     14:04:01 -> 14:04:05   4.8s   <- leader dequeued: evaluated
    #     14:03:00 -> 14:03:00   8ms    <- standby dequeued: no-op
    #     14:02:00 -> 14:02:00   8ms    <- standby dequeued: no-op
    #     14:01:01 -> 14:01:01   8ms    <- standby dequeued: no-op
    #     ...
    #
    # Effect: a finding took 2 minutes to appear and 12 minutes to clear, on a
    # 1-minute cron. Every rule in the system ran at an unpredictable fraction of
    # its declared cadence — including the ones whose whole purpose is catching
    # silent failures. B-511 saw this symptom and read it as a consequence of a
    # WEDGED leader tick; the measurements above show the standby wins routinely
    # with nothing wedged at all.
    #
    # The guard is also unnecessary for its stated purpose. Exclusivity does not
    # come from it: Oban already guarantees exactly one execution of each
    # inserted cron job, cluster-wide. Doing the work on whichever node dequeues
    # satisfies "exactly one full evaluate+dispatch per minute" precisely, which
    # is the actual invariant. The guard added a second, weaker condition on top
    # and turned a guarantee into a coin flip.
    #
    # Leadership is still OBSERVED, because a tick running off-leader is worth
    # being able to see — it just no longer vetoes the work.
    leader? = OpsCenter.Monitoring.LeaderElection.leader?()

    if !leader? do
      Logger.debug("MonitoringTick: running on the non-leader node (expected; B-831)")
    end

    # 2026-08-27 flap guard: a post-swap boot tick can run before the shared
    # DB pool is fully usable. Every rule's safe_read then fails to [] and a
    # dispatch would resolve EVERY active alert, which re-fires one minute
    # later — observed fleet-wide at 08:43:07→08:44:04 that morning (one
    # recovery notification per alert). A one-query canary closes the class:
    # if the platform cannot answer SELECT 1, dispatch is skipped ENTIRELY —
    # no upserts, no resolves. The deadman (`monitoring_dispatch_stale`)
    # firing in that window is honest: monitoring genuinely did not run.
    if platform_readable?() do
      dispatch_tick()
    else
      Logger.warning(
        "MonitoringTick: platform DB not readable — skipping evaluate+dispatch entirely " <>
          "(resolving on unavailable data is the 2026-08-27 flap class)"
      )
    end
  end

  defp dispatch_tick do
    # B-023: cross-project rules only — per-project rules are handled
    # reactively by ProjectMonitor GenServers.
    #
    # 2026-08-27: the skipped-rule set rides along — a rule that crashed,
    # threw, or timed out must not have its active alerts resolved by
    # absence (dispatch/2's skip_resolution_for). Same class as the canary
    # above, but scoped to one sick rule instead of the whole platform.
    {findings, skipped} = Monitoring.evaluate_cross_project_with_skips()

    if skipped != [] do
      Logger.warning(
        "MonitoringTick: #{length(skipped)} rule(s) could not evaluate — " <>
          "their alerts are held, not resolved: " <>
          Enum.map_join(skipped, ", ", &inspect/1)
      )
    end

    # B-1071: job-fired rules ride along with the skipped set. Their `evaluate/0`
    # honestly returns `[]` because a job owns their findings — but absence-based
    # resolution cannot tell that apart from "recovered", and would resolve every
    # advisory alert on the tick after it was raised.
    Monitoring.dispatch(findings,
      skip_resolution_for: skipped ++ Monitoring.Registry.job_fired_rules()
    )

    # B-447/B-875: record that a full evaluate+dispatch completed. Written only
    # after `dispatch/1` RETURNS — a hung tick (killed by timeout/1, discarded)
    # must never look like dispatch health.
    #
    # B-875: this is a persisted row rather than only telemetry because the
    # DispatchWatchdog deadman keys on it, and `:telemetry` handlers are
    # node-local. While the leader was the only node that dispatched, a
    # node-local clock was equivalent to a cluster-wide one. B-831 removed that
    # guarantee three lines up: whichever node dequeues does the work. So the
    # leader's clock advanced only on the ticks the leader happened to win, and
    # a ~10-minute run won by the other node paged `monitoring_dispatch_stale`
    # at CRITICAL on a completely healthy fleet — roughly once a day.
    #
    # The telemetry event stays: it is a legitimate public event and other
    # consumers may attach. It is simply no longer what the deadman trusts.
    record_dispatch(length(findings))

    :telemetry.execute(
      [:ops_center, :monitoring, :dispatched],
      %{findings: length(findings)},
      %{}
    )

    if findings != [] do
      Logger.info(
        "MonitoringTick: #{length(findings)} finding(s) — " <>
          Enum.map_join(findings, " ", fn f ->
            "#{f.rule_module |> Module.split() |> List.last()}/#{f.scope_key || "platform"}"
          end)
      )
    end

    :ok
  end

  # Canary for the 2026-08-27 flap guard — see perform/1. Deliberately the
  # cheapest possible read (no table, no planning): the question is only
  # "can this node reach the database at all right now".
  defp platform_readable? do
    {:ok, _} = Ecto.Adapters.SQL.query(OpsCenter.Repo, "SELECT 1")
    true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  # B-875. Deliberately does NOT fail the tick: the dispatch it is recording has
  # already happened, and with `max_attempts: 1` a raise here would discard a job
  # that did its work. It logs at ERROR instead, because the consequence is not
  # cosmetic — an unrecorded dispatch will eventually read as silence and page
  # `monitoring_dispatch_stale`. That is the right direction to fail (a deadman
  # that cannot confirm liveness should alarm), but the log line is what tells
  # the operator the alert is about the WRITE and not about dispatch itself.
  defp record_dispatch(findings_count) do
    case OpsCenter.Domain.MonitoringDispatchState.record_dispatch(
           DateTime.utc_now(),
           to_string(node()),
           findings_count,
           authorize?: false
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> log_record_failure(inspect(reason))
    end
  rescue
    # A DB outage raises rather than returning an error tuple, and that is
    # precisely the case that matters here, so both shapes are handled.
    e -> log_record_failure(Exception.message(e))
  end

  defp log_record_failure(reason) do
    Logger.error(
      "MonitoringTick: dispatch completed but recording it failed " <>
        "(monitoring_dispatch_stale may fire despite healthy dispatch): #{reason}"
    )

    :ok
  end
end
