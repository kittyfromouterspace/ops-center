defmodule OpsCenter.Monitoring.Rules.DbDiskPressure do
  @moduledoc """
  B-054: **Patroni data directory disk usage approaching capacity.**

  Runs `df` on `/var/lib/postgresql` via the local shell (since ops_center
  runs on the same host as the database). Fires when disk usage exceeds
  warning or critical thresholds.

  Ships in `:shadow` mode.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.PostgresMonitor
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Capacity."}

  @warning_threshold 75
  @critical_threshold 90

  @impl true
  def runbook_path, do: "db-capacity.md"

  @impl true
  def route, do: :notify

  @impl true
  def evaluate do
    case PostgresMonitor.get_patroni_disk_pct() do
      {:ok, pct} when pct >= @warning_threshold ->
        severity = if pct >= @critical_threshold, do: :critical, else: :warning
        host = System.get_env("SERVER_NAME", "unknown")

        [
          %Finding{
            rule_module: __MODULE__,
            scope_key: "patroni",
            severity: severity,
            message: "Patroni data directory disk at #{pct}% on #{host}",
            metadata: %{
              "host" => host,
              "disk_pct" => pct,
              "recommended_action" => "Free space in /var/lib/postgresql or extend the disk."
            }
          }
        ]

      _ ->
        []
    end
  end

  @impl true
  def remediation_hint do
    "Free space in /var/lib/postgresql (clean old WAL, logs, or extend the disk). " <>
      "Check `df -h /var/lib/postgresql` on both servers."
  end
end
