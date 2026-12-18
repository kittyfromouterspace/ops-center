defmodule OpsCenter.Jobs.CostAllocationRollup do
  @moduledoc """
  B-671 (epic B-668): roll a billing month's usage into persisted per-mission-group
  `cost_allocations` recharge rows.

  Runs monthly (config.exs cron, 5:00 UTC on the 1st → bills the previous full
  month) on the Oban leader, and on demand via `run/1`. Reduces
  `replica_usage_samples` for the month (`Aggregator`), applies the pool-split
  policy (`CostModel`), and upserts one row per mission_group. Idempotent —
  `(mission_group, period_start)` upsert means a re-run (corrected pool total, late
  close) overwrites in place, so this is safe to re-fire.

  On-demand for any month:

      OpsCenter.Jobs.CostAllocationRollup.run("2026-07")
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.CostAllocation.Aggregator
  alias OpsCenter.CostAllocation.CostAllocation
  alias OpsCenter.CostAllocation.CostModel
  alias OpsCenter.CostAllocation.Period

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    run(args["month"])
  end

  @doc """
  Compute + persist the rollup for `month` (a YYYY-MM string, or nil for the
  previous full month). Returns `{:ok, %{month:, groups:, recharge_cents:}}`.
  """
  def run(month \\ nil) do
    case Period.resolve(month) do
      {:ok, period} ->
        # Stores the month's per-project usage too (ProjectUsageMonth), so the
        # raw samples can be pruned after 40 days.
        usage = Aggregator.close_month(period)
        declared = Aggregator.declared_ram_by_group()

        records = CostModel.allocate(usage, declared, period.start_date, period.end_date)

        persisted =
          Enum.map(records, fn attrs ->
            CostAllocation.upsert!(attrs, authorize?: false)
          end)

        recharge = records |> Enum.map(& &1.monthly_cost_cents) |> Enum.sum()

        Logger.info(
          "CostAllocationRollup: #{period.label} — #{length(persisted)} groups, " <>
            "recharge #{recharge} cents (#{CostModel.config()[:currency]})"
        )

        {:ok, %{month: period.label, groups: length(persisted), recharge_cents: recharge}}

      {:error, reason} ->
        Logger.error("CostAllocationRollup: #{inspect(reason)}")
        {:error, reason}
    end
  end
end
