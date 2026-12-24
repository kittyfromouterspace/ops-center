defmodule OpsCenter.Monitoring.Rules.MysqlTablesNotGroupReady do
  @moduledoc """
  B-45: **tables the MySQL group cannot replicate.**

  Group Replication refuses every write to a table that is not InnoDB or has
  neither a primary key nor a unique key over NOT NULL columns. The role
  refuses to form a group over such tables, but a later migration can add one;
  the site then fails on its first write to it. This rule asks the group's
  writable host (`MariaDBAdmin.unfit_tables/1`) and names each table.

  Fleets without a group (every host's group view empty) produce nothing. A
  primary that does not answer produces nothing either: `MysqlGroupDegraded`
  reports an unreachable group.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.MariaDBAdmin
  alias OpsCenter.Monitoring.Finding

  @impl true
  def remediation,
    do: %{owner: :human, action: nil, note: "The app's schema needs a primary key or InnoDB; a migration fixes it."}

  @impl true
  def runbook_path, do: "sql-redis-failover.md"

  @impl true
  def slo_id, do: nil

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: nil

  @impl true
  def remediation_hint do
    "Add a primary key to each named table (or a unique key over NOT NULL columns), and move " <>
      "non-InnoDB tables to InnoDB (ALTER TABLE ... ENGINE=InnoDB), through the app's migrations. " <>
      "Until then every write to them fails. Runbook sql-redis-failover, \"Tables the group cannot replicate\"."
  end

  @impl true
  def evaluate do
    hosts = Enum.filter(MariaDBAdmin.host_names(), &(MariaDBAdmin.engine(&1) == :mysql))

    in_group? = Enum.any?(hosts, &match?({:ok, [_ | _]}, MariaDBAdmin.group_members(&1)))

    tables =
      if in_group? do
        case Enum.find(MariaDBAdmin.writable_hosts(), &(&1 in hosts)) do
          nil -> {:error, :no_writable_host}
          primary -> MariaDBAdmin.unfit_tables(primary)
        end
      else
        {:ok, []}
      end

    findings_for(in_group?, tables)
  end

  @doc false
  @spec findings_for(boolean(), {:ok, [String.t()]} | {:error, term()}) :: [Finding.t()]
  def findings_for(true, {:ok, [_ | _] = tables}) do
    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: "mysql-unfit-tables",
        severity: :warning,
        message:
          "MySQL group refuses writes to #{length(tables)} table(s): " <>
            Enum.map_join(tables, ", ", &describe/1) <> ".",
        metadata: %{"tables" => tables}
      }
    ]
  end

  def findings_for(_in_group?, _tables), do: []

  defp describe(entry) do
    case String.split(entry, ":", parts: 2) do
      [table, "no_primary_key"] -> "#{table} (no primary key)"
      [table, "engine_" <> engine] -> "#{table} (engine #{engine})"
      _ -> entry
    end
  end
end
