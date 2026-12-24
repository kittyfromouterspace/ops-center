defmodule OpsCenter.Monitoring.Rules.MysqlGroupDegraded do
  @moduledoc """
  B-31: **the MySQL group has no primary, or cannot lose another member.**

  With three members (both compute hosts and the db voter) the SQL host
  service runs Group Replication and elects its primary by itself. That only
  stays true while a majority is ONLINE: with one member gone the group still
  works but the next loss stops all writes, and nothing else would say so.

  ## Detection

  Every configured MySQL host is asked for its group view
  (`MariaDBAdmin.group_members/1`). The view that contains an ONLINE primary
  is used (a member cut off from the majority only sees itself); with none,
  any non-empty view.

    * **no primary (critical):** no view has an ONLINE PRIMARY. Writes fail on
      every site that uses MySQL.
    * **members missing (warning):** fewer ONLINE members than expected
      (`:mysql_group_expected_members`, default 3), naming the others' states.
    * **unreadable (warning):** no host answered at all.

  Fleets without a group (every view empty: an async pair or a single host)
  produce nothing.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.MariaDBAdmin
  alias OpsCenter.Monitoring.Finding

  @impl true
  def remediation,
    do: %{
      owner: :human,
      action: nil,
      note: "The group heals itself when members come back; a lost majority needs the runbook."
    }

  @impl true
  def runbook_path, do: "sql-redis-failover.md"

  @impl true
  def slo_id, do: nil

  @impl true
  def route, do: :page

  @impl true
  def shadow_until, do: nil

  @impl true
  def remediation_hint do
    "On any member: `opscenter-mysql-group state`. A member that is down rejoins by itself when it " <>
      "starts; one stuck in ERROR: `systemctl restart mariadb` there. No primary anywhere: runbook " <>
      "sql-redis-failover, \"Full outage\"."
  end

  @impl true
  def evaluate do
    MariaDBAdmin.host_names()
    |> Enum.filter(&(MariaDBAdmin.engine(&1) == :mysql))
    |> Map.new(&{&1, MariaDBAdmin.group_members(&1)})
    |> findings_for(Application.get_env(:ops_center, :mysql_group_expected_members, 3))
  end

  @doc false
  @spec findings_for(%{String.t() => {:ok, [map()]} | {:error, term()}}, pos_integer()) :: [
          Finding.t()
        ]
  def findings_for(views, expected) do
    readable = for {_host, {:ok, members}} <- views, do: members
    groups = Enum.reject(readable, &(&1 == []))

    cond do
      views != %{} and readable == [] ->
        [
          finding(
            "mysql-group-unreadable",
            :warning,
            "No MySQL host answered the group query.",
            %{}
          )
        ]

      groups == [] ->
        []

      true ->
        view = Enum.find(groups, &has_primary?/1) || hd(groups)
        primary_findings(view) ++ size_findings(view, expected)
    end
  end

  defp has_primary?(members), do: Enum.any?(members, &(&1.state == "ONLINE" and &1.role == "PRIMARY"))

  defp primary_findings(view) do
    if has_primary?(view) do
      []
    else
      [
        finding(
          "mysql-group-primary",
          :critical,
          "The MySQL group has no ONLINE primary: writes fail on every MySQL site (#{describe(view)}).",
          %{"members" => describe(view)}
        )
      ]
    end
  end

  defp size_findings(view, expected) do
    online = Enum.count(view, &(&1.state == "ONLINE"))

    if online < expected do
      others = view |> Enum.reject(&(&1.state == "ONLINE")) |> describe()
      detail = if others == "", do: "", else: "; not ONLINE: #{others}"

      [
        finding(
          "mysql-group-members",
          :warning,
          "MySQL group has #{online} of #{expected} members ONLINE#{detail}. " <>
            "The next lost member stops all writes.",
          %{"online" => online, "expected" => expected}
        )
      ]
    else
      []
    end
  end

  defp describe(members), do: Enum.map_join(members, ", ", &"#{&1.host} #{&1.state}")

  defp finding(scope, severity, message, metadata) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: scope,
      severity: severity,
      message: message,
      metadata: metadata
    }
  end
end
