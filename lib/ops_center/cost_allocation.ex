defmodule OpsCenter.CostAllocation do
  @moduledoc """
  Fleet cost-allocation domain (B-671, epic B-668).

  Turns the raw cgroup usage series (`replica_usage_samples`, B-670) into monthly
  per-mission-group recharge numbers so graduated entities (ExampleApp,
  other.example.org) can be billed for their compute share and the OpsCenter operating
  deficit closed. Its own Ash Domain (like `OpsCenter.Planning`) — not part of
  `OpsCenter.Domain`'s resource block — but rides the same `OpsCenter.Repo`.

  Pieces:

    * `CostAllocation` — the persisted monthly recharge rows (`cost_allocations`).
    * `Aggregator` — reduces the usage samples over a month (pure reads).
    * `CostModel` — the pure pool-split policy (RAM-weighted share, Meili carve-out,
      absorption).
    * `Report` — the read-only MCP surface (`project_usage_monthly`,
      `cost_allocation_report`).
    * `OpsCenter.Jobs.CostAllocationRollup` — the Oban worker that persists rows.
  """
  use Ash.Domain,
    otp_app: :ops_center,
    extensions: [AshAi]

  alias OpsCenter.CostAllocation.Report

  tools do
    tool :project_usage_monthly, Report, :project_usage_monthly,
      description:
        "Per-project fleet compute usage for a month (CPU-seconds, RAM footprint, IO) from cgroup samples — the raw input to cost recharge. Arg: month (YYYY-MM, default previous full month)."

    tool :cost_allocation_report, Report, :cost_allocation_report,
      description:
        "Per-mission-group monthly compute recharge (RAM-weighted share of the compute pool; Meilisearch to example_app; incubating/control-plane absorbed). Persisted rows if the rollup ran, else computed live. Arg: month (YYYY-MM, default previous full month)."
  end

  resources do
    resource OpsCenter.CostAllocation.CostAllocation
    resource OpsCenter.CostAllocation.ProjectUsageMonth
    resource Report
  end
end
