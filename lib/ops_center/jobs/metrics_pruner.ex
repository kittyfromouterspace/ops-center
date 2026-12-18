defmodule OpsCenter.Jobs.MetricsPruner do
  @moduledoc """
  Daily retention prune of the `metrics` table (B-447).

  Host/VM metric rows are written continuously (per-server rows every
  heartbeat) and were never pruned: the table reached 1.24M rows / 440 MB
  by 2026-07-02, which is what turned DiskHigh's (then-unbounded) read
  into the tick-wedging hang. Retention keeps the table at a size where
  every consumer stays cheap; nothing reads past a few days (dashboards
  read short ranges, DiskHigh reads the last 5 minutes).

  Retention defaults to 30 days, tunable via
  `config :ops_center, :metrics_retention_days`.

  ## Downsampling past 7 days (B-2567)

  Rows older than `@raw_days` are folded into one row per series per hour: the
  hour's average as `value`, with `labels.rollup = "hour"`, `labels.samples`
  (the count) and `labels.max`. The series key is (server, vm, project, type,
  labels); labels are stable (`source`, plus `window` for load). Each day is
  one statement (a data-modifying CTE): the raw rows are deleted and their
  hourly averages inserted together, or not at all. Rollup rows are never
  rolled up again, so a re-run is a no-op. Every reader of `metrics` looks
  back an hour or less (`MetricHelpers.recent_query/1`, DiskHigh,
  HostSwapHigh), so nothing loses resolution it reads.

  Deletes run in bounded batches (same pattern as
  `PruneReconcilerDecisions`) so the first run's ~1M-row backlog cannot
  hold a long transaction. Runs at 3:20 AM UTC — before the 4:20 audit
  prune, after the 2:30 backup.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Repo

  require Logger

  @default_retention_days 30
  @raw_days 7
  @batch_size 50_000
  # The first run deletes ~1M+ rows in ~25 batches; leave headroom.
  @max_batches 100

  @impl Oban.Worker
  def perform(_job) do
    days = retention_days()

    # Two passes: recorded_at is the semantically-correct clock and is
    # indexed (B-447); rows with a NULL recorded_at (defensive — should
    # not exist) fall back to inserted_at so they cannot accumulate
    # forever.
    pruned = prune_by_recorded_at(days) + prune_null_recorded_at(days)
    {folded, hourly} = downsample(DateTime.utc_now(), days)

    if pruned > 0 or folded > 0 do
      Logger.info(
        "MetricsPruner: pruned #{pruned} metrics rows older than #{days}d; " <>
          "folded #{folded} raw rows older than #{@raw_days}d into #{hourly} hourly rows"
      )
    end

    :ok
  end

  @doc """
  Fold raw rows older than `@raw_days` (and inside the retention window) into
  hourly averages, one day per statement. Returns `{raw rows folded, hourly
  rows written}`.
  """
  @spec downsample(DateTime.t(), pos_integer()) :: {non_neg_integer(), non_neg_integer()}
  def downsample(now, retention_days \\ @default_retention_days) do
    today = DateTime.to_date(now)

    Enum.reduce(@raw_days..retention_days, {0, 0}, fn back, {f, h} ->
      day = Date.add(today, -back)
      {:ok, from} = DateTime.new(day, ~T[00:00:00])
      upto = DateTime.shift(from, day: 1)
      # The newest day only up to the 7-day line, never past it.
      upto = Enum.min([upto, DateTime.shift(now, day: -@raw_days)], DateTime)

      if DateTime.before?(from, upto) do
        {df, dh} = fold_window(from, upto)
        {f + df, h + dh}
      else
        {f, h}
      end
    end)
  end

  defp fold_window(from, upto) do
    %{rows: [[folded, hourly]]} =
      Repo.query!(
        """
        WITH raw AS (
          DELETE FROM metrics
          WHERE recorded_at >= $1 AND recorded_at < $2
            AND (labels IS NULL OR NOT (labels ? 'rollup'))
          RETURNING server_id, vm_id, project_id, metric_type, value, unit, recorded_at, labels
        ), hourly AS (
          INSERT INTO metrics (id, server_id, vm_id, project_id, metric_type, value, unit,
                               recorded_at, labels, inserted_at, updated_at)
          SELECT gen_random_uuid(), server_id, vm_id, project_id, metric_type, avg(value), max(unit),
                 date_trunc('hour', recorded_at),
                 COALESCE(labels, '{}'::jsonb)
                   || jsonb_build_object('rollup', 'hour', 'samples', count(*), 'max', max(value)),
                 now() AT TIME ZONE 'utc', now() AT TIME ZONE 'utc'
          FROM raw
          GROUP BY server_id, vm_id, project_id, metric_type, labels, date_trunc('hour', recorded_at)
          RETURNING 1
        )
        SELECT (SELECT count(*) FROM raw), (SELECT count(*) FROM hourly)
        """,
        [from, upto],
        timeout: 120_000
      )

    {folded, hourly}
  end

  defp retention_days do
    Application.get_env(:ops_center, :metrics_retention_days, @default_retention_days)
  end

  # Batched delete: each round is one bounded transaction; stops when a batch
  # comes back short or the safety cap is hit. Takes a closure so the loop is
  # shared while each WHERE stays a LITERAL at its own `Repo.query` call site.
  # The predicate used to be interpolated (`WHERE #{where_clause}`); both
  # callers passed literals, so it was never exploitable, but nothing
  # structural said so and sobelow flagged it (SQL.Query).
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

  # The semantically-correct clock, and the one B-447 indexed.
  defp prune_by_recorded_at(days) do
    prune_batched(fn ->
      Repo.query(
        """
        DELETE FROM metrics WHERE id IN (
          SELECT id FROM metrics
          WHERE recorded_at < (now() AT TIME ZONE 'utc') - make_interval(days => $1)
          LIMIT $2
        )
        """,
        [days, @batch_size],
        timeout: 60_000
      )
    end)
  end

  # Defensive second pass: rows with a NULL recorded_at should not exist, but if
  # any do they must not accumulate forever, so they age out on inserted_at.
  defp prune_null_recorded_at(days) do
    prune_batched(fn ->
      Repo.query(
        """
        DELETE FROM metrics WHERE id IN (
          SELECT id FROM metrics
          WHERE recorded_at IS NULL
            AND inserted_at < (now() AT TIME ZONE 'utc') - make_interval(days => $1)
          LIMIT $2
        )
        """,
        [days, @batch_size],
        timeout: 60_000
      )
    end)
  end
end
