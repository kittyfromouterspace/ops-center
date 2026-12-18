defmodule OpsCenter.Jobs.ReplicaUsageSamplePruner do
  @moduledoc """
  B-670 (epic B-668): retention prune of `replica_usage_samples`.

  The cost series is written once per minute per live replica (single writer:
  `OpsCenter.Jobs.SampleReplicaUsage`). Raw rows are kept `@raw_retention_days`
  (40). Was 13 months (2026-11-07): by November the table held 2.49M rows and
  906 MB, ~620k rows a month, dumped nightly to tarsnap.

  What needs the raw series:

    * `ReplicaCpu` (B-1546) and `VmOomKilled`: the last few minutes.
    * `CostAllocationRollup`: the previous month, on the 1st.
    * `project_usage_monthly`: any month. It now reads stored
      `ProjectUsageMonth` rows for closed months (`Aggregator.usage_for_period/2`).

  So the 13 months were only ever for re-aggregating old months. **Rollup before
  delete:** before deleting anything, the pruner stores (`Aggregator.close_month/2`)
  every closed month that has raw rows older than the cutoff and no stored rows
  yet. 40 days covers the in-progress month plus the previous one until the 1st's
  rollup and a late re-run. The first run backfills every month since the series
  began (2026-07).

  Deletes run in bounded batches so a large backlog can never hold a long
  transaction or starve the Oban leader (mirrors
  `OpsCenter.Jobs.PruneReconcilerDecisions`). Deleting rows does not shrink the
  table file; a one-off `VACUUM FULL` / `pg_repack` is the recovery, see
  `infrastructure/runbooks/host-services.md`.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.CostAllocation.Aggregator
  alias OpsCenter.CostAllocation.Period
  alias OpsCenter.Repo

  require Logger

  @raw_retention_days 40
  @batch_size 50_000
  @max_batches 500

  @doc "Raw retention in days."
  def raw_retention_days, do: @raw_retention_days

  @impl Oban.Worker
  def perform(_job) do
    {:ok, %{closed: closed, pruned: pruned}} = run(DateTime.utc_now())

    if pruned > 0 or closed != [] do
      Logger.info(
        "ReplicaUsageSamplePruner: stored #{length(closed)} month(s) #{inspect(closed)}; " <>
          "pruned #{pruned} replica_usage_samples (>#{@raw_retention_days}d)"
      )
    end

    :ok
  end

  @doc """
  One sweep at `now`: store every closed month the delete will touch, then
  delete raw rows older than the cutoff. If storing any month raises, nothing
  is deleted.
  """
  @spec run(DateTime.t()) :: {:ok, %{closed: [String.t()], pruned: non_neg_integer()}}
  def run(now) do
    cutoff = DateTime.shift(now, day: -@raw_retention_days)
    closed = close_months_before(cutoff, now)
    {:ok, %{closed: closed, pruned: prune_before(cutoff)}}
  end

  # Every month from the oldest raw row up to and including the cutoff's month.
  # The cutoff is 40 days back, so its month has always ended.
  defp close_months_before(cutoff, now) do
    case Repo.query!("SELECT min(sampled_at) FROM replica_usage_samples WHERE sampled_at < $1", [
           cutoff
         ]) do
      %{rows: [[nil]]} ->
        []

      %{rows: [[%NaiveDateTime{} = oldest]]} ->
        oldest
        |> NaiveDateTime.to_date()
        |> months_through(DateTime.to_date(cutoff))
        |> Enum.flat_map(&close(&1, now))

      %{rows: [[%DateTime{} = oldest]]} ->
        oldest
        |> DateTime.to_date()
        |> months_through(DateTime.to_date(cutoff))
        |> Enum.flat_map(&close(&1, now))
    end
  end

  defp months_through(from, to) do
    from = Date.beginning_of_month(from)
    to = Date.beginning_of_month(to)

    from
    |> Stream.iterate(&Date.shift(&1, month: 1))
    |> Enum.take_while(&(Date.compare(&1, to) != :gt))
  end

  defp close(month_start, now) do
    period = Period.of_date(month_start)

    if Aggregator.stored?(period) do
      []
    else
      Aggregator.close_month(period, now)
      [period.label]
    end
  end

  # Batched delete: each round is one bounded transaction; stops when a batch
  # comes back short or the safety cap is hit. Takes a closure so the loop is
  # shared while the SQL stays a LITERAL at its `Repo.query` call site — the
  # table name used to be interpolated (`DELETE FROM #{table}`), which was never
  # exploitable with a single literal caller but was flagged by sobelow
  # (SQL.Query) because nothing structural prevented a computed one.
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

  defp prune_before(cutoff) do
    prune_batched(fn ->
      Repo.query(
        """
        DELETE FROM replica_usage_samples WHERE id IN (
          SELECT id FROM replica_usage_samples
          WHERE sampled_at < $1
          LIMIT $2
        )
        """,
        [cutoff, @batch_size],
        timeout: 60_000
      )
    end)
  end
end
