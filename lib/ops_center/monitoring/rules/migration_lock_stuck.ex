defmodule OpsCenter.Monitoring.Rules.MigrationLockStuck do
  @moduledoc """
  2026-06-25: **a migrate is wedging the `schema_migrations` lock.**

  The exampleapp outage: one migrate connection was reaped mid-run, leaving it
  `idle in transaction` holding `LOCK TABLE schema_migrations IN SHARE UPDATE
  EXCLUSIVE MODE`. With `lock_timeout = 0` the next 136 migrates (every
  example_app-family role, every host) piled up waiting **forever** → every fresh
  web boot hung in migrate before binding `:4000` → `app.example.com` 503. The only
  signal anyone had was "exampleapp is down."

  This rule is the canary. `pg_stat_activity` is **instance-wide** on the Patroni
  leader (where ops_center's own `Repo` writes), so one query across the whole
  cluster surfaces a stuck/contended migration lock in ANY project's database —
  no per-project connection needed.

  The release-side fix (a `lock_timeout` + tight `idle_in_transaction_session_timeout`
  on the migration connection, example_app `Release.migrate`) should make this rare
  and self-clearing; this rule catches the case a connection without those bounds
  (an older release, another app, a genuinely long migration) wedges the lock.

  ## Fires when

  Any connection has held or waited on `LOCK TABLE schema_migrations` for longer
  than 180 s (a normal migration takes the lock for well under a second).
  `:critical` once it crosses the pileup threshold (600 s, or several blocked
  connections — an active deploy wedge that will 503 fresh deploys); `:warning`
  otherwise. Read failures stay quiet (DB-health rules own DB-down signalling).
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :gap, action: nil, note: "Needs a fenced 'terminate the schema_migrations lock holder' action."}

  # A normal migration holds the schema_migrations lock for milliseconds; brief
  # contention during a rolling deploy is seconds. >180 s means stuck.
  @stuck_after_seconds 180
  # An outright wedge (the 2026-06-25 shape) — page-worthy.
  @critical_after_seconds 600
  @critical_waiters 4

  @impl true
  def runbook_path, do: "migration-lock-stuck.md"

  @impl true
  def route, do: :notify

  @impl true
  def evaluate do
    case lock_state() do
      {:ok, nil} -> []
      {:ok, {datname, waiters, oldest_age_s}} -> findings(datname, waiters, oldest_age_s)
      :error -> []
    end
  end

  @doc """
  Pure finding builder — separated from the DB read so tests need no database.
  `waiters` connections are on the `schema_migrations` lock in `datname`, the
  oldest for `oldest_age_s` seconds.
  """
  def findings(_datname, _waiters, oldest_age_s) when oldest_age_s < @stuck_after_seconds, do: []

  def findings(datname, waiters, oldest_age_s) do
    severity =
      if oldest_age_s >= @critical_after_seconds or waiters >= @critical_waiters,
        do: :critical,
        else: :warning

    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: "migration_lock:#{datname}",
        severity: severity,
        message:
          "#{waiters} connection(s) on LOCK TABLE schema_migrations in '#{datname}' for up to " <>
            "#{oldest_age_s}s — a migrate is wedged (exampleapp 2026-06-25 shape); fresh deploys " <>
            "and VM boots will hang in migrate until the lock is released",
        metadata: %{
          "database" => datname,
          "blocked_connections" => waiters,
          "oldest_age_s" => oldest_age_s,
          "recommended_action" =>
            "On the Patroni leader: SELECT pid, state, now()-xact_start, left(query,60) " <>
              "FROM pg_stat_activity WHERE query ILIKE '%schema_migrations%' ORDER BY xact_start; " <>
              "terminate the idle-in-transaction HOLDER (pg_terminate_backend(pid)) to release " <>
              "the lock — the waiters then drain. Runbook: migration-lock-stuck.md."
        }
      }
    ]
  end

  @impl true
  def remediation_hint do
    "A migration is holding/waiting on the schema_migrations lock too long — fresh VM " <>
      "boots hang in migrate (the exampleapp 2026-06-25 outage). Terminate the stuck " <>
      "idle-in-transaction holder on the Patroni leader. Runbook: migration-lock-stuck.md."
  end

  # Instance-wide pg_stat_activity on the leader: the worst database's connection
  # count + oldest transaction age among connections on the schema_migrations
  # lock. A connection PAST the lock (running migration DDL) has a different
  # `query` and is correctly NOT matched — only holders/waiters on the LOCK are.
  defp lock_state do
    sql = """
    SELECT datname,
           count(*),
           coalesce(extract(epoch from max((now() at time zone 'utc') - xact_start))::bigint, 0)
    FROM pg_stat_activity
    WHERE query ILIKE '%lock table%schema_migrations%'
      AND xact_start IS NOT NULL
    GROUP BY datname
    ORDER BY 3 DESC
    LIMIT 1
    """

    case OpsCenter.Repo.query(sql, []) do
      {:ok, %{rows: []}} ->
        {:ok, nil}

      {:ok, %{rows: [[datname, waiters, oldest_age_s]]}} ->
        {:ok, {datname || "unknown", waiters || 0, oldest_age_s || 0}}

      other ->
        Logger.warning("MigrationLockStuck: query failed: #{inspect(other)}")
        :error
    end
  end
end
