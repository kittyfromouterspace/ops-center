defmodule OpsCenter.Monitoring.Rules.PgBouncerPoolWedged do
  @moduledoc """
  B-2252: **a host's PgBouncer holds zero leader connections for a database its
  VMs use, while other hosts hold theirs.**

  The 2026-10-24 a compute host incident in one line: one 15 s connect timeout, then a
  cancel storm, and the `example_app` pool held no server connection for 22 hours.
  Both a compute host example_app VMs were out of HAProxy while heartbeats, deploy status
  and client-slot counts all read healthy. The detection core, and why it reads
  the leader's `pg_stat_activity` per source host rather than the pooler's admin
  console, is `OpsCenter.Monitoring.PgBouncerPools`.

  ## Findings

  * `pgbouncer_pool:<server>` — that host's pooler is wedged for the listed
    databases. `:critical`, because every VM of those projects on the host is
    refused, and a single-homed placement (example_app ingest) is simply down.
  * `pgbouncer_pool:visibility` — this check is blind: ops_center's role cannot
    see other roles' `client_addr` (missing `pg_read_all_stats`). A blind check
    that reads as quiet is the failure this ticket is about, so it says so out loud.

  Remediation is `Convergers.PgBouncerPool`, which restarts the wedged host's
  pgbouncer under a confirmation window, bounded attempts, and a fleet-wide
  fence. An alert that outlives its grace means that self-heal failed.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.PgBouncerPools

  @impl true
  def remediation,
    do: %{
      owner: :converger,
      action: nil,
      note: "Convergers.PgBouncerPool restarts the wedged host's pgbouncer (confirmed, bounded, fleet-wide fence)."
    }

  @impl true
  def runbook_path, do: "pgbouncer-pool-wedged.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "F"

  # The converger needs its 5-minute confirmation window plus a restart; give it
  # that long before a human is told the self-heal did not happen.
  @impl true
  def notify_grace_seconds, do: 600

  @impl true
  def remediation_hint do
    "A host's PgBouncer holds 0 connections to the leader for a database its VMs use, while " <>
      "other hosts hold theirs. The pool is wedged, not idle (min_pool_size keeps 5). " <>
      "Confirm on the leader: `SELECT datname, client_addr, count(*) FROM pg_stat_activity " <>
      "GROUP BY 1,2` (10.80.N.1 = serverN, 127.0.0.1 = the leader's own pooler). Fix: " <>
      "`systemctl restart pgbouncer` on THAT host (seconds-long blip for its projects; peers " <>
      "serve). Do not kill backends on the leader: the other hosts' connections are healthy. " <>
      "See pgbouncer-pool-wedged.md."
  end

  @impl true
  def evaluate do
    case PgBouncerPools.observe() do
      {:ok, observed} -> findings(observed)
      {:error, _} -> []
    end
  end

  @doc "Pure: findings from an `PgBouncerPools.observe/0` result. Public for tests."
  @spec findings(map()) :: [Finding.t()]
  def findings(%{visible?: false}) do
    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: "pgbouncer_pool:visibility",
        severity: :warning,
        message:
          "PgBouncerPoolWedged is BLIND: ops_center's DB role cannot see other roles' " <>
            "client_addr in pg_stat_activity (not a member of pg_read_all_stats), so a wedged " <>
            "pooler would read as quiet. Grant it: create-databases.yml postgresql_monitor_roles.",
        metadata: %{
          "recommended_action" => "GRANT pg_read_all_stats TO ops_center (Ansible: create-databases.yml)"
        }
      }
    ]
  end

  def findings(%{counts: counts, expected: expected}) do
    counts
    |> PgBouncerPools.wedged(expected)
    |> Enum.map(&finding/1)
  end

  defp finding(%{server: server, databases: dbs, peer_backends: peers, fleet_wide?: fleet_wide?}) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: "pgbouncer_pool:#{server}",
      severity: :critical,
      message:
        "#{server}: PgBouncer holds 0 leader connections for #{Enum.join(dbs, ", ")} while " <>
          "other hosts hold #{peers |> Map.values() |> Enum.sum()}. The pool is WEDGED; every VM of " <>
          "these projects on #{server} is refused (B-2252: 22 h unseen on 2026-10-24)." <>
          if(fleet_wide?,
            do: " Several hosts at once: suspect the leader/network, not one pooler.",
            else: ""
          ),
      metadata: %{
        "server" => server,
        "databases" => dbs,
        "peer_backends" => peers,
        "fleet_wide" => fleet_wide?,
        "recommended_action" =>
          if(fleet_wide?,
            do: "Several poolers wedged at once — check the leader and the mesh before restarting anything.",
            else: "systemctl restart pgbouncer on #{server} (Convergers.PgBouncerPool does this when authoritative)."
          )
      }
    }
  end
end
