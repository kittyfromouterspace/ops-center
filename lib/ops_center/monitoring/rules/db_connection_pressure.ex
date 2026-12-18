defmodule OpsCenter.Monitoring.Rules.DbConnectionPressure do
  @moduledoc """
  B-054: **Database connection utilisation approaching max_connections.**

  Queries the `Database` resource for `connection_count` and `max_connections`.
  Fires when utilisation exceeds warning/critical thresholds.

  Ships in `:shadow` mode.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Database
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Capacity / an app connection leak."}

  @warning_threshold 70
  @critical_threshold 90

  @impl true
  def runbook_path, do: "db-capacity.md"

  @impl true
  def route, do: :notify

  @impl true
  def evaluate do
    case safe_read(Database) do
      {:ok, databases} ->
        databases
        |> Enum.reject(&(is_nil(&1.max_connections) or &1.max_connections == 0))
        |> Enum.flat_map(fn db ->
          count = db.connection_count || 0
          max = db.max_connections
          pct = if max > 0, do: count / max * 100, else: 0

          if pct >= @warning_threshold do
            severity = if pct >= @critical_threshold, do: :critical, else: :warning

            [
              %Finding{
                rule_module: __MODULE__,
                scope_key: db.name || "unknown",
                severity: severity,
                message: "Database #{db.name} connections at #{round(pct)}% (#{count}/#{max})",
                metadata: %{
                  "database_name" => db.name,
                  "connection_count" => count,
                  "max_connections" => max,
                  "utilisation_pct" => round(pct)
                }
              }
            ]
          else
            []
          end
        end)

      _ ->
        []
    end
  end

  @impl true
  def remediation_hint do
    "Check for connection leaks in the application pool. " <>
      "Consider reducing pool_size or increasing max_connections on the server."
  end
end
