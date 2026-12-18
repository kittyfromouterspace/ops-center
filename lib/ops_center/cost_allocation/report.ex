defmodule OpsCenter.CostAllocation.Report do
  @moduledoc """
  B-671 (epic B-668): read-only cost-allocation MCP surface. No data layer — two
  generic read actions exposed as MCP tools (mirrors `FleetStatus`):

    * `project_usage_monthly` — the raw per-project usage aggregation for a month
      (live from `replica_usage_samples`), the input side of the recharge.
    * `cost_allocation_report` — the per-mission-group recharge for a month: the
      persisted `cost_allocations` rows if the rollup has run, otherwise computed
      live so an agent can see the in-progress month before month-end.

  Any authenticated operator may call these (same lane as the other observability
  tools). Read-only: nothing here mutates infrastructure or persists.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.CostAllocation,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.CostAllocation.Aggregator
  alias OpsCenter.CostAllocation.CostAllocation
  alias OpsCenter.CostAllocation.CostModel
  alias OpsCenter.CostAllocation.Period

  actions do
    action :project_usage_monthly, {:array, :map} do
      description "Per-project compute usage for a month from cgroup samples (replica_usage_samples): CPU-seconds, RAM footprint MB, mean anon MB, peak MB, IO read/write bytes, sample count, and the mission_group each rolls up to. The raw input to the recharge. `month` is YYYY-MM (default: the previous full month; \"current\" for the in-progress month). Read-only."

      argument :month, :string do
        allow_nil? true

        description "Billing month as YYYY-MM. Omit for the previous full month; \"current\" for the in-progress month."
      end

      run fn input, _ctx ->
        with {:ok, period} <- Period.resolve(input.arguments[:month]) do
          {:ok, Aggregator.usage_for_period(period)}
        end
      end
    end

    action :cost_allocation_report, :map do
      description "Per-mission-group monthly recharge for a month: RAM-weighted compute share, Meilisearch carved 100% to example_app, incubating/control-plane groups absorbed (charge 0). Returns the persisted cost_allocations rows if the month-end rollup has run, else computes live. Each row carries the recharge cents + the full source snapshot (weight basis, share, members). `month` is YYYY-MM (default: previous full month). Read-only — the recharge numbers, not an invoice send."

      argument :month, :string do
        allow_nil? true

        description "Billing month as YYYY-MM. Omit for the previous full month; \"current\" for the in-progress month."
      end

      run fn input, ctx ->
        with {:ok, period} <- Period.resolve(input.arguments[:month]) do
          {:ok, report(period, ctx)}
        end
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type([:read, :action]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if actor_attribute_equals(:platform_role, :user)
    end
  end

  # Persisted rows if present; otherwise a live computation of the same shape so
  # the current in-progress month is answerable before the rollup writes it.
  defp report(period, ctx) do
    actor = ctx && Map.get(ctx, :actor)

    persisted =
      case CostAllocation.for_period(period.start_date, actor: actor, authorize?: false) do
        {:ok, rows} -> rows
        _ -> []
      end

    {source, rows} =
      if persisted == [] do
        {"computed",
         period
         |> Aggregator.usage_for_period()
         |> CostModel.allocate(
           Aggregator.declared_ram_by_group(),
           period.start_date,
           period.end_date
         )
         |> Enum.map(&present_computed/1)}
      else
        {"persisted", Enum.map(persisted, &present_persisted/1)}
      end

    %{
      "month" => period.label,
      "source" => source,
      "currency" => (List.first(rows) || %{})["currency"] || CostModel.config()[:currency],
      "total_recharge_cents" => rows |> Enum.map(&(&1["monthly_cost_cents"] || 0)) |> Enum.sum(),
      "groups" => rows
    }
  end

  defp present_computed(r) do
    %{
      "mission_group" => r.mission_group,
      "monthly_cost_cents" => r.monthly_cost_cents,
      "currency" => r.currency,
      "cpu_seconds" => r.cpu_seconds,
      "mem_footprint_mb" => r.mem_footprint_mb,
      "peak_mem_mb" => r.peak_mem_mb,
      "read_bytes" => r.read_bytes,
      "write_bytes" => r.write_bytes,
      "snapshot" => r.source_snapshot_json
    }
  end

  defp present_persisted(r) do
    %{
      "mission_group" => r.mission_group,
      "monthly_cost_cents" => r.monthly_cost_cents,
      "currency" => r.currency,
      "cpu_seconds" => r.cpu_seconds,
      "mem_footprint_mb" => r.mem_footprint_mb,
      "peak_mem_mb" => r.peak_mem_mb,
      "read_bytes" => r.read_bytes,
      "write_bytes" => r.write_bytes,
      "snapshot" => r.source_snapshot_json
    }
  end
end
