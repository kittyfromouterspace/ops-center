defmodule OpsCenter.Monitoring.Rules.PatroniLeaderAbsent do
  @moduledoc """
  Alert 6 from the proposal: **Patroni leader absent / no replication ≥1 min.**

  Writes are about to fail platform-wide. The database layer is the
  foundation everything else sits on; if it can't accept writes, deploys
  queue up, heartbeats can't be recorded, and the reconciler itself
  chokes.

  ## Detection

  Two signals:

  1. **No replication lag recorded** — `DatabaseMonitor` writes
     `replication_lag_seconds` from `pg_stat_replication`. If the value
     is `nil` for >1 minute, either no replica is streaming (leader
     absent) or the monitoring path itself is broken.
  2. **Replication lag > 30 seconds** — the replica is falling behind
     fast enough that a failover would lose significant data.

  Either signal fires the alert. The 1-minute floor avoids paging on a
  single missed `DatabaseMonitor` tick.

  ## Scope

  Platform-wide singleton. The database layer is shared infrastructure;
  a leader loss affects every project simultaneously.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Database
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :converger, action: nil, note: "Patroni's own failover elects a leader in ~30s."}

  @lag_threshold_seconds 30
  @stale_threshold_seconds 60
  @max_stale_hours 1

  @impl true
  def runbook_path, do: "patroni-leader-absent.md"

  @impl true
  def slo_id, do: "E"

  @impl true
  def remediation_hint do
    "Patroni runbook: check patronictl list for leader status. If no leader, trigger failover. " <>
      "Check replication slots and WAL archiving. A failover takes ~30s; if longer, check etcd consensus."
  end

  @impl true
  def evaluate do
    case safe_read(Database) do
      {:ok, databases} ->
        findings = Enum.flat_map(databases, &evaluate_database/1)

        if findings == [] do
          []
          # De-duplicate: one finding per platform, not one per database
        else
          [
            %Finding{
              rule_module: __MODULE__,
              scope_key: nil,
              severity: :critical,
              message: "Patroni replication issue: #{Enum.map_join(findings, ", ", & &1.message)}",
              metadata: %{
                "database_details" =>
                  Enum.map(findings, fn f ->
                    f.metadata["database"]
                  end)
              }
            }
          ]
        end

      _ ->
        []
    end
  end

  defp evaluate_database(db) do
    cond do
      # Skip databases that haven't been successfully monitored in the last hour.
      # Stale rows (e.g. ops_center_recover, template databases) should not
      # produce false-positive pages.
      very_stale?(db) ->
        []

      is_nil(db.replication_lag_seconds) and stale?(db) ->
        [
          %Finding{
            rule_module: __MODULE__,
            scope_key: nil,
            severity: :critical,
            message: "#{db.name}: no replication streaming",
            metadata: %{
              "database" => %{
                name: db.name,
                status: db.status,
                replication_lag_seconds: nil,
                # updated_at is proven non-nil here by Elixir 1.20's type system —
                # the old `&&` guard was dead
                updated_at: DateTime.to_iso8601(db.updated_at)
              }
            }
          }
        ]

      not is_nil(db.replication_lag_seconds) and
          db.replication_lag_seconds > @lag_threshold_seconds ->
        [
          %Finding{
            rule_module: __MODULE__,
            scope_key: nil,
            severity: :critical,
            message: "#{db.name}: replication lag #{db.replication_lag_seconds}s",
            metadata: %{
              "database" => %{
                name: db.name,
                status: db.status,
                replication_lag_seconds: db.replication_lag_seconds,
                # updated_at is proven non-nil here by Elixir 1.20's type system —
                # the old `&&` guard was dead
                updated_at: DateTime.to_iso8601(db.updated_at)
              }
            }
          }
        ]

      true ->
        []
    end
  end

  # (catch-all removed: Elixir 1.20's type system proves every db here has a
  # DateTime updated_at, so the implicit-"stale" fallback was unreachable)
  defp stale?(%{updated_at: %DateTime{} = ts}) do
    DateTime.diff(DateTime.utc_now(), ts, :second) > @stale_threshold_seconds
  end

  defp very_stale?(%{updated_at: %DateTime{} = ts}) do
    DateTime.diff(DateTime.utc_now(), ts, :second) > @max_stale_hours * 3600
  end

  defp very_stale?(_), do: true
end
