defmodule OpsCenter.Monitoring.Rules.VmDiskPressure do
  @moduledoc """
  B-053: **VM rootfs disk usage approaching capacity.**

  Evaluated by `MonitoringTick` every 60s. Queries all `ReplicaState` rows
  with non-nil `disk_used_mb`/`disk_total_mb` and flags any replica whose
  disk percentage exceeds the warning or critical threshold.

  ## Thresholds

  | Tier   | Threshold | Rationale |
  |--------|-----------|-----------|
  | Notify | ≥ 75%     | Enough lead time for a build+swap cycle |
  | Page   | ≥ 90%     | One log rotation away from crash |

  ## Scope

  Per-replica (`{project_slug, server_name}`). The scope key includes both
  the project and server so two replicas of the same project each get their
  own finding.

  Ships in `:shadow` mode; promote to `:active` after one clean week.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :converger,
      action: nil,
      note: "Convergers.DiskPressure recycles a VM whose data is all in S3 (last-resort backstop)."
    }

  @warning_threshold 75
  @critical_threshold 90

  @impl true
  def runbook_path, do: "vm-capacity.md"

  @impl true
  def route, do: :notify

  @impl true
  def evaluate do
    with {:ok, replicas} <- safe_read(ReplicaState),
         {:ok, projects} <- safe_read(Project),
         {:ok, servers} <- safe_read(Server) do
      project_by_id = Map.new(projects, &{&1.id, &1})
      server_by_id = Map.new(servers, &{&1.id, &1})

      replicas
      |> Enum.reject(&skip?/1)
      |> Enum.flat_map(fn replica ->
        pct = ReplicaState.disk_pct(replica)

        if is_number(pct) and pct >= @warning_threshold do
          project = Map.get(project_by_id, replica.project_id)
          server = Map.get(server_by_id, replica.server_id)

          slug = (project && project.slug) || "?"
          name = (server && server.name) || "?"

          severity = if pct >= @critical_threshold, do: :critical, else: :warning

          [
            %Finding{
              rule_module: __MODULE__,
              scope_key: "#{slug}/#{name}",
              severity: severity,
              message:
                "VM #{slug}/#{name} disk at #{round(pct)}% " <>
                  "(#{replica.disk_used_mb}/#{replica.disk_total_mb} MB)",
              metadata: %{
                "project_slug" => slug,
                "server_name" => name,
                "disk_pct" => round(pct),
                "disk_used_mb" => replica.disk_used_mb,
                "disk_total_mb" => replica.disk_total_mb,
                "recommended_action" =>
                  "Consider increasing Project.disk_size_mb or rebuilding the prebaked image with a larger size."
              }
            }
          ]
        else
          []
        end
      end)
    else
      _ -> []
    end
  end

  @impl true
  def remediation_hint do
    "Increase disk_size_mb on the project or rebuild the prebaked image larger. " <>
      "See runbook vm-capacity.md for step-by-step instructions."
  end

  defp skip?(replica) do
    # Dead or missing VMs don't report resource data; skip them.
    # health values that indicate the VM isn't reporting:
    replica.health in [:down, :missing, :unknown] or
      is_nil(replica.disk_used_mb) or
      is_nil(replica.disk_total_mb) or
      replica.disk_total_mb == 0
  end
end
