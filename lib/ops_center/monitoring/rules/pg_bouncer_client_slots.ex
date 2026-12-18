defmodule OpsCenter.Monitoring.Rules.PgBouncerClientSlots do
  @moduledoc """
  **A pooler is running out of CLIENT SLOTS** (B-1004).

  `max_client_conn` is a wall, not a gradient. Under it everything is normal;
  past it PgBouncer refuses every new client with `FATAL: no more connections
  allowed`, live replicas cannot obtain a connection, the app's `/health` blocks
  on its DB probe until HAProxy's 3 s check times out (`L7TOUT`), the backend is
  marked DOWN, and if the peer flaps in the same window the backend has zero
  servers — a 503. That is the 2026-08-08 app.example.com outage, end to end.

  ## Why this rule exists when two connection rules already do

  `DbConnectionPressure` and `PgBouncerQueueing` watch **pool** saturation
  (`cl_waiting`, server-side pool exhaustion). That is a different failure: it
  means work is queueing behind busy backends. Client-slot exhaustion means the
  pooler will not *accept the socket at all* — every pool can be idle while the
  host is at the wall. Neither rule looks at it, so **a build host sat at 964/1000
  entirely invisibly** while a compute host went over the edge.

  ## The diagnostic must not connect to PgBouncer

  The obvious implementation — `SHOW POOLS` over the admin console — goes blind
  exactly when it matters, because at the ceiling you cannot open a connection
  to ask. It was useless during the incident. So the count comes from OUTSIDE:
  `Fusebox.HostFacts` counts established sockets on :6432 (no privilege needed)
  and reads the limit from a file Ansible renders from the same variable as
  `pgbouncer.ini` (B-1049's lesson: derive, never mirror).

  ## Absent pooler is not a healthy pooler

  A host that reports no `pgbouncer` section (the db voter — a db_voter, correctly
  running no pooler) yields `nil` scalars and is SKIPPED. It must never render
  as "a pooler at 0%", which would be a quiet false negative on the exact class
  of host where nobody would think to look.

  ## Thresholds

  Warning at #{70}%, critical at #{85}%. Both are well below the wall on
  purpose: the leak that caused the outage accrued at ~90 slots/day of deploys,
  so 85% still leaves days of warning, and the fix (find the leak, or restart
  the pooler) is not an emergency if you know early. Raising `max_client_conn`
  is NOT the fix — it only moves the wall.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Find the leak; raising max_client_conn only moves the wall."}

  @warn_pct 70
  @crit_pct 85

  @impl true
  def runbook_path, do: "db-capacity.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "F"

  # Ships in shadow for a week: the fleet's steady-state client counts are
  # 20-40% today, so this should be silent — but the counts move with deploy
  # cadence and the point of the window is to learn the real ceiling before it
  # starts paging anyone.
  @impl true
  def shadow_until, do: ~U[2026-08-17 00:00:00Z]

  @impl true
  def remediation_hint do
    "A pooler is approaching max_client_conn. Do NOT raise max_client_conn — it only moves " <>
      "the wall. Find the leak first: on the host, `ss -tn state established '( sport = :6432 )'` " <>
      "and compare each source IP against the running VMs (`pgrep -af firecracker`); slots held " <>
      "by IPs with no VM are leaked by abruptly-killed guests (B-1004). Note `SHOW POOLS` cannot " <>
      "diagnose this — at the ceiling you cannot connect to ask. Immediate relief is " <>
      "`systemctl restart pgbouncer` (brief blip for every project on the host). See db-capacity.md."
  end

  @impl true
  def evaluate do
    case safe_read(HostFact) do
      {:ok, facts} -> findings_from(facts)
      _ -> []
    end
  end

  @doc """
  Pure core. Public for tests.

  Skips any host whose pooler facts are absent or incomplete — a missing limit
  makes the percentage meaningless, and guessing a denominator would invent a
  reading rather than admit an unknown one.
  """
  @spec findings_from([map()]) :: [Finding.t()]
  def findings_from(facts) do
    Enum.flat_map(facts, fn fact ->
      case severity_for(fact.pgbouncer_client_pct) do
        nil -> []
        severity -> [finding(fact, severity)]
      end
    end)
  end

  @doc "Severity from client-slot %: nil (quiet) / :warning / :critical. Pure."
  def severity_for(pct) when is_integer(pct) and pct >= @crit_pct, do: :critical
  def severity_for(pct) when is_integer(pct) and pct >= @warn_pct, do: :warning
  def severity_for(_), do: nil

  defp finding(fact, severity) do
    clients = fact.pgbouncer_clients
    max = fact.pgbouncer_max_client_conn
    pct = fact.pgbouncer_client_pct

    %Finding{
      rule_module: __MODULE__,
      scope_key: fact.server_name,
      severity: severity,
      message:
        "#{fact.server_name}: PgBouncer client slots #{clients}/#{max} (#{pct}%) — " <>
          "past max_client_conn every new client is REFUSED and /health blocks until " <>
          "HAProxy times it out. Find the leak; do not raise max_client_conn.",
      metadata: %{
        "server" => fact.server_name,
        "pgbouncer_clients" => clients,
        "pgbouncer_max_client_conn" => max,
        "pgbouncer_client_pct" => pct,
        "warning_pct" => @warn_pct,
        "critical_pct" => @crit_pct,
        "collected_at" => fact.collected_at && DateTime.to_iso8601(fact.collected_at)
      }
    }
  end
end
