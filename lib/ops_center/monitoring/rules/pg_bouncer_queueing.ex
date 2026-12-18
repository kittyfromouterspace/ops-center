defmodule OpsCenter.Monitoring.Rules.PgBouncerQueueing do
  @moduledoc """
  B-054: **PgBouncer has clients waiting — pool saturation.**

  Queries the `Database` resource for `pgbouncer_cl_waiting`. Fires when
  any database has waiting clients (the pool is saturated and requests
  are queueing).

  Ships in `:shadow` mode.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Database
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Capacity / slow queries."}

  @impl true
  def runbook_path, do: "db-capacity.md"

  @impl true
  def route, do: :notify

  @impl true
  def evaluate do
    case safe_read(Database) do
      {:ok, databases} ->
        Enum.flat_map(databases, fn db ->
          waiting = db.pgbouncer_cl_waiting || 0

          if waiting > 0 do
            [
              %Finding{
                rule_module: __MODULE__,
                scope_key: db.name || "unknown",
                severity: :warning,
                message: "PgBouncer #{db.name} has #{waiting} client(s) waiting — pool saturated",
                metadata: %{
                  "database_name" => db.name,
                  "cl_waiting" => waiting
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
    "Pool saturated — increase default_pool_size in PgBouncer config or " <>
      "check for slow queries blocking connections."
  end
end
