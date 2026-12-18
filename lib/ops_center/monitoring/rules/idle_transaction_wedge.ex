defmodule OpsCenter.Monitoring.Rules.IdleTransactionWedge do
  @moduledoc """
  2026-07-30 (B-849): **a transaction is sitting open, and other sessions are
  queueing behind it.**

  One `create_backlog_item` stalled mid-transaction while the control plane was
  swapping, holding the `NumberAllocator` advisory lock. 22 sessions piled up
  behind it. Nobody noticed for 28 minutes, and it was only found because
  somebody thought to look in `pg_stat_activity` by hand.

  B-849 removed that particular lock. This rule exists for the shape, not the
  instance: **any** long-lived open transaction on the leader can serialise
  unrelated work, and this class had no coverage at all.

  ## Why `idle_in_transaction_session_timeout` is not enough

  It has been set cluster-wide at 5 min since B-108, and it was in effect
  throughout the incident. It did not help, for two reasons worth stating:

  * A session **waiting on a lock** is `active`, not `idle in transaction`. The
    timeout does not apply to waiters at all.
  * It bounds each holder individually, so a queue drains one victim per timeout
    window. 22 waiters whose clients had also given up cost 22 × 5 min — which
    is exactly the "terminating the head blocker did not fix it" behaviour
    observed.

  So the timeout is a floor-sweeper, not a defence. Seeing the queue form is.

  ## Fires when

  Any session has held an open transaction for longer than 120 s while either
  `idle in transaction` (a holder whose client went away) or blocked on a `Lock`
  (a waiter). ops_center's own writes are sub-second, so 120 s is already far
  outside normal.

  `:critical` once a queue has actually formed — 3+ sessions, or an age past
  600 s. `:warning` for a lone straggler. Read failures stay quiet; DB-health
  rules own DB-down signalling.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :gap, action: nil, note: "Needs a fenced 'terminate stale transaction cohort on the leader' action."}

  # ops_center's transactions are sub-second inserts. Two minutes open is not a
  # slow query, it is a stall.
  @wedged_after_seconds 120
  # A queue has formed, or one session is most of the way to a 5-minute reap.
  @critical_after_seconds 600
  @critical_sessions 3

  @impl true
  def runbook_path, do: "idle-transaction-wedge.md"

  @impl true
  def route, do: :notify

  @impl true
  def evaluate do
    case wedge_state() do
      {:ok, nil} ->
        []

      {:ok, {datname, holders, waiters, oldest_age_s}} ->
        findings(datname, holders, waiters, oldest_age_s)

      :error ->
        []
    end
  end

  @doc """
  Pure finding builder — separated from the DB read so tests need no database.

  `holders` sessions are `idle in transaction` and `waiters` are blocked on a
  lock, in `datname`, the oldest open for `oldest_age_s` seconds.
  """
  def findings(_datname, _holders, _waiters, oldest_age_s) when oldest_age_s < @wedged_after_seconds, do: []

  def findings(datname, holders, waiters, oldest_age_s) do
    sessions = holders + waiters

    severity =
      if oldest_age_s >= @critical_after_seconds or sessions >= @critical_sessions,
        do: :critical,
        else: :warning

    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: "idle_transaction:#{datname}",
        severity: severity,
        message:
          "#{holders} session(s) idle in transaction and #{waiters} blocked on a lock in " <>
            "'#{datname}', oldest open #{oldest_age_s}s — an abandoned transaction serialises " <>
            "everything behind it (B-849: 22 sessions, 28 minutes, 11 duplicated tickets)",
        metadata: %{
          "database" => datname,
          "idle_in_transaction" => holders,
          "blocked_on_lock" => waiters,
          "oldest_age_s" => oldest_age_s,
          "recommended_action" =>
            "On the Patroni leader, terminate the WHOLE cohort in one pass — killing the head " <>
              "blocker alone re-wedges at the new head, because each waiter's client has also " <>
              "given up. Runbook: idle-transaction-wedge.md."
        }
      }
    ]
  end

  @impl true
  def remediation_hint do
    "A long-open transaction on the Patroni leader is holding other sessions behind it. " <>
      "Terminate the whole cohort of stale transactions in one pass, not one at a time. " <>
      "Runbook: idle-transaction-wedge.md."
  end

  # Instance-wide pg_stat_activity on the leader (where ops_center's Repo writes),
  # so one query covers every project database. The predicate is deliberately the
  # same one the runbook uses to clear the wedge by hand: a HOLDER is idle in an
  # open transaction, a WAITER is active and blocked on a Lock. A session running
  # a genuinely long query is neither, and is correctly not matched.
  defp wedge_state do
    sql = """
    SELECT datname,
           count(*) FILTER (WHERE state = 'idle in transaction'),
           count(*) FILTER (WHERE state = 'active'),
           coalesce(extract(epoch from max((now() at time zone 'utc') - xact_start))::bigint, 0)
    FROM pg_stat_activity
    WHERE xact_start IS NOT NULL
      AND xact_start < (now() at time zone 'utc') - make_interval(secs => $1::int)
      AND (state = 'idle in transaction'
           OR (state = 'active' AND wait_event_type = 'Lock'))
    GROUP BY datname
    ORDER BY 4 DESC
    LIMIT 1
    """

    case OpsCenter.Repo.query(sql, [@wedged_after_seconds]) do
      {:ok, %{rows: []}} ->
        {:ok, nil}

      {:ok, %{rows: [[datname, holders, waiters, oldest_age_s]]}} ->
        {:ok, {datname || "unknown", holders || 0, waiters || 0, oldest_age_s || 0}}

      other ->
        Logger.warning("IdleTransactionWedge: query failed: #{inspect(other)}")
        :error
    end
  end
end
