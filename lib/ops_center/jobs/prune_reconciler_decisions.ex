defmodule OpsCenter.Jobs.PruneReconcilerDecisions do
  @moduledoc """
  Daily retention prune of control-plane audit tables (B-107).

  `reconciler_decisions` gains ~19k rows/day by design (the ShadowRun liveness
  series writes one row per (project, server) pair every minute — manifest
  §2.6); unpruned it reached 1.1M rows / 526 MB by 2026-06-07 and its hot
  reads were burning leader CPU on every tick. Manifest §4 invariant 6
  requires decisions be persisted and reconstructable, **within the retention
  window** — 14 days is ample for incident forensics (no incident review has
  ever reached past a few days).

  Also prunes terminal `alerts` rows older than 90 days: the alert lifecycle
  upserts heavily (TOAST'd metadata), and old resolved alerts duplicate what
  the incident archive already keeps. NOTE: deleting rows does not shrink the
  already-bloated file — see `infrastructure/runbooks/host-services.md`
  §"Audit-table retention" for the one-off repack.

  Deletes run in bounded batches so the first run (a ~1M-row backlog) cannot
  hold a long transaction or starve the leader; each batch is its own
  transaction and the loop yields between batches.

  Runs at 4:20 AM UTC via Oban Cron — after the 3:30 Meilisearch snapshot and
  the 4:00 public-endpoint prune; with the B-107 `inserted_at` index each batch
  is an index-range delete, seconds of work in steady state.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Repo

  require Logger

  @decisions_retention_days 14
  @alerts_retention_days 90
  # B-529: read-only project-DB query audit trail. 30 days is ample for "who
  # read what" review; the table is low-volume (admin-gated queries only).
  @query_audits_retention_days 30
  # B-445 §A: start_vm_for_version sub-step timings. ~7 rows per VM start;
  # at the observed fleet rate (26,904 swap_start_new decisions / 14 d) that
  # is well under the reconciler_decisions volume, but it is the same KIND of
  # thing — a liveness/forensics series, not a permanent record — so it gets
  # the same 14-day window per manifest §4 invariant 6.
  @vm_start_steps_retention_days 14
  # B-800: one row per MCP tools/call. A usage/ergonomics series, not a
  # permanent record — 30 days is more than enough to answer "which tools do
  # agents get wrong" and to show a payload fix moved the numbers.
  @mcp_tool_calls_retention_days 30
  # B-2321: build/gate step timings. Builds and gates are rare next to VM
  # starts, so deadline percentiles need the longer window.
  @step_timings_retention_days 90
  # B-2479: the insight signal store. Long enough to replay a quarter of
  # alerts/log findings through the correlator and scorer (B-2481).
  @signals_retention_days 90
  @batch_size 50_000
  # Generous bound: the very first run deletes ~1M rows in ~20 batches.
  @max_batches 100

  @impl Oban.Worker
  def perform(_job) do
    decisions = prune_reconciler_decisions()
    alerts = prune_alerts()
    query_audits = prune_query_audits()
    vm_start_steps = prune_vm_start_steps()
    mcp_tool_calls = prune_mcp_tool_calls()
    step_timings = prune_step_timings()
    signals = prune_signals()

    if decisions + alerts + query_audits + vm_start_steps + mcp_tool_calls + step_timings +
         signals > 0 do
      Logger.info(
        "PruneReconcilerDecisions: pruned #{decisions} reconciler_decisions (>#{@decisions_retention_days}d), " <>
          "#{alerts} terminal alerts (>#{@alerts_retention_days}d), " <>
          "#{query_audits} query_audits (>#{@query_audits_retention_days}d), " <>
          "#{vm_start_steps} vm_start_steps (>#{@vm_start_steps_retention_days}d), " <>
          "#{mcp_tool_calls} mcp_tool_calls (>#{@mcp_tool_calls_retention_days}d), " <>
          "#{step_timings} step_timings (>#{@step_timings_retention_days}d), " <>
          "#{signals} signals (>#{@signals_retention_days}d)"
      )
    end

    :ok
  end

  # Batched delete: each round trips one bounded transaction; stops when a batch
  # comes back short or the safety cap is hit. Takes a closure so the loop is
  # shared while every SQL string stays a LITERAL at its own `Repo.query` call.
  defp prune_batched(run_batch) when is_function(run_batch, 0) do
    Enum.reduce_while(1..@max_batches, 0, fn _i, total ->
      {:ok, %{num_rows: count}} = run_batch.()

      if count < @batch_size do
        {:halt, total + count}
      else
        {:cont, total + count}
      end
    end)
  end

  # One function per prunable table, each with its statement written out in full.
  #
  # This was a single query with `#{table}`, `#{ts_column}` and `#{extra_where}`
  # interpolated. Every caller passed a compile-time literal, so it was never
  # exploitable — but that rested on the habits of callers rather than on
  # anything structural, and sobelow flagged it (SQL.Query) for exactly that
  # reason. Postgres cannot bind a table name as a parameter, so the only way to
  # remove the interpolation is to write the statements out.
  #
  # Note the SQL must be literal *at the `Repo.query` call site*: hoisting it
  # into a `delete_sql(table)` helper and passing the result still trips the
  # check, because the analyser cannot see where a variable came from. Hence a
  # closure per table rather than a lookup.
  #
  # Adding a sixth prunable table means adding a function here. Retention days
  # and batch size remain bound parameters ($1, $2).
  defp prune_reconciler_decisions do
    prune_batched(fn ->
      Repo.query(
        """
        DELETE FROM reconciler_decisions WHERE id IN (
          SELECT id FROM reconciler_decisions
          WHERE inserted_at < (now() AT TIME ZONE 'utc') - make_interval(days => $1)
          LIMIT $2
        )
        """,
        [@decisions_retention_days, @batch_size],
        timeout: 60_000
      )
    end)
  end

  # Terminal alerts only — an open alert is never retention-pruned, however old.
  defp prune_alerts do
    prune_batched(fn ->
      Repo.query(
        """
        DELETE FROM alerts WHERE id IN (
          SELECT id FROM alerts
          WHERE updated_at < (now() AT TIME ZONE 'utc') - make_interval(days => $1)
            AND status = 'resolved'
          LIMIT $2
        )
        """,
        [@alerts_retention_days, @batch_size],
        timeout: 60_000
      )
    end)
  end

  defp prune_query_audits do
    prune_batched(fn ->
      Repo.query(
        """
        DELETE FROM query_audits WHERE id IN (
          SELECT id FROM query_audits
          WHERE executed_at < (now() AT TIME ZONE 'utc') - make_interval(days => $1)
          LIMIT $2
        )
        """,
        [@query_audits_retention_days, @batch_size],
        timeout: 60_000
      )
    end)
  end

  defp prune_vm_start_steps do
    prune_batched(fn ->
      Repo.query(
        """
        DELETE FROM vm_start_steps WHERE id IN (
          SELECT id FROM vm_start_steps
          WHERE occurred_at < (now() AT TIME ZONE 'utc') - make_interval(days => $1)
          LIMIT $2
        )
        """,
        [@vm_start_steps_retention_days, @batch_size],
        timeout: 60_000
      )
    end)
  end

  defp prune_step_timings do
    prune_batched(fn ->
      Repo.query(
        """
        DELETE FROM step_timings WHERE id IN (
          SELECT id FROM step_timings
          WHERE occurred_at < (now() AT TIME ZONE 'utc') - make_interval(days => $1)
          LIMIT $2
        )
        """,
        [@step_timings_retention_days, @batch_size],
        timeout: 60_000
      )
    end)
  end

  defp prune_signals do
    prune_batched(fn ->
      Repo.query(
        """
        DELETE FROM signals WHERE id IN (
          SELECT id FROM signals
          WHERE observed_at < (now() AT TIME ZONE 'utc') - make_interval(days => $1)
          LIMIT $2
        )
        """,
        [@signals_retention_days, @batch_size],
        timeout: 60_000
      )
    end)
  end

  defp prune_mcp_tool_calls do
    prune_batched(fn ->
      Repo.query(
        """
        DELETE FROM mcp_tool_calls WHERE id IN (
          SELECT id FROM mcp_tool_calls
          WHERE called_at < (now() AT TIME ZONE 'utc') - make_interval(days => $1)
          LIMIT $2
        )
        """,
        [@mcp_tool_calls_retention_days, @batch_size],
        timeout: 60_000
      )
    end)
  end
end
