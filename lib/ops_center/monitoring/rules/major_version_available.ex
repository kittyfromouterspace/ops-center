defmodule OpsCenter.Monitoring.Rules.MajorVersionAvailable do
  @moduledoc """
  B-1071: **a control-plane package has a newer MAJOR version available.**

  ## The policy this implements

  Minors roll on their own; majors never do. A Postgres major is a migration
  with a downtime window, a rollback plan and — on this fleet specifically — a
  cross-glibc collation hazard on the replicas (B-146/B-166) and a `pg_upgrade`
  system-identifier trap that Patroni rejects (B-230). It is not a package
  upgrade, and nothing should ever perform it unattended.

  But the opposite failure is real too, and it is the one that actually happened
  elsewhere in this fleet: a version pinned "for safety" and then never revisited
  goes stale in silence. Falco sat on 0.43.1 while 0.44.1 shipped, on a security
  tool, because a pin removed the question rather than answering it.

  So the policy is: **apt is not allowed to cross a major boundary, and we are
  not allowed to forget that one is available.** This rule is the second half.

  Nothing enforces the first half artificially — a new Postgres major arrives as
  a NEW package (`postgresql-18`), never as an upgrade of `postgresql-17`, so apt
  will not cross it on its own and needs no blacklist entry. That is why
  `common_unattended_blacklist` is empty.

  ## Detection

  `fleet-package-scan` reports `major_available` per control app as
  `%{"running" => "17", "newest" => "18"}`, where `running` is read from the
  RUNNING server's binary path — not `psql --version` (the client; a build host has an
  18 client and no server) and not `pg_lsclusters` (empty fleet-wide, because
  Patroni owns the data dir outside postgresql-common's registry).

  A host that runs no such server reports nothing and is silent here.

  ## Tier: notify, and it will stay lit

  Deliberately. This is a standing decision to be scheduled, not an event — it
  stays active until the fleet moves or someone changes the policy, exactly like
  `HostUpdatesPending`. It is scoped per (server, package) so moving one host
  resolves that host.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.AdvisoryWaiver
  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Majors are staged human upgrades by design."}

  @stale_threshold_seconds 300

  # Same bound HostUpdatesPending uses for the out-of-band scan: past this the
  # numbers describe a scan that may no longer be running.
  @scan_stale_threshold_seconds 10_800

  @impl true
  def runbook_path, do: "major-version-available.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "F"

  @impl true
  def shadow_until, do: ~U[2026-09-13 00:00:00Z]

  @impl true
  def remediation_hint do
    "A newer MAJOR version is available. Do NOT let apt take it and do not " <>
      "treat this as a patch — on this fleet a Postgres major means: single-node " <>
      "FIRST (B-230 — pg_upgrade mints a new system identifier and Patroni " <>
      "rejects it against the DCS `initialize` key), then REINDEX on the replicas " <>
      "before any promotion (B-146/B-166 cross-glibc collation hazard on server3). " <>
      "The correct outcome of this alert is a scheduled migration or an explicit " <>
      "decision to stay — not silence. See major-version-available.md."
  end

  @impl true
  def evaluate do
    case safe_read(HostFact) do
      {:ok, facts} -> facts |> findings() |> reject_decided(active_waivers())
      _ -> []
    end
  end

  @doc """
  Pure core: one finding per (host, package) whose major is behind. Public so the
  matrix is testable without a fleet.
  """
  def findings(facts, now \\ DateTime.utc_now()) do
    facts
    |> Enum.filter(&fresh?(&1, now))
    |> Enum.flat_map(&host_findings/1)
  end

  defp host_findings(fact) do
    updates = fact |> Map.get(:updates) |> ensure_map()

    if scan_fresh?(updates) do
      updates
      |> Map.get("major_available")
      |> ensure_map()
      |> Enum.flat_map(&package_finding(&1, Map.get(fact, :server_name)))
    else
      []
    end
  end

  defp package_finding({pkg, %{} = info}, server) do
    running = parse_major(info["running"])
    newest = parse_major(info["newest"])

    # Both must parse. A missing or unparseable side is "cannot tell", and an
    # invented comparison here would either invent a migration or hide one.
    if is_integer(running) and is_integer(newest) and newest > running do
      [
        %Finding{
          rule_module: __MODULE__,
          scope_key: "#{server}/#{pkg}",
          severity: :warning,
          message:
            "#{server} runs #{pkg} #{running} and #{newest} is available. " <>
              "Majors are never taken automatically on this fleet — this is a " <>
              "scheduled migration, or a deliberate decision to stay. It is here " <>
              "so the choice is made rather than forgotten.",
          metadata: %{
            "server" => server,
            "package" => pkg,
            "running_major" => running,
            "newest_major" => newest
          }
        }
      ]
    else
      []
    end
  end

  defp package_finding(_, _), do: []

  @doc """
  Drop findings whose "stay" decision is recorded (pure).

  The decision is an `AdvisoryWaiver` with `package_name` = the package and
  `advisory_id` = `"major-<newest>"` (e.g. `postgresql` / `major-18`), with the
  reason and a review date. It covers that one major: when a newer one appears
  the finding returns, and when the review date passes it returns too. Before
  this the alert's own message asked for "a deliberate decision to stay" with
  nowhere to put one, so it was re-muted every week (several hosts, from 2026-09).
  """
  def reject_decided(findings, waivers) do
    Enum.reject(findings, fn f ->
      AdvisoryWaiver.waived?(
        waivers,
        f.metadata["package"],
        "major-#{f.metadata["newest_major"]}",
        nil
      )
    end)
  end

  # Fail closed: unreadable waivers decide nothing.
  defp active_waivers do
    case AdvisoryWaiver.active(authorize?: false) do
      {:ok, waivers} -> waivers
      _ -> []
    end
  rescue
    _ -> []
  end

  defp parse_major(v) when is_integer(v), do: v

  defp parse_major(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp parse_major(_), do: nil

  defp scan_fresh?(updates) do
    case Map.get(updates, "package_scan_age_s") do
      age when is_integer(age) -> age < @scan_stale_threshold_seconds
      _ -> false
    end
  end

  defp fresh?(%{collected_at: %DateTime{} = ts}, now), do: DateTime.diff(now, ts, :second) < @stale_threshold_seconds

  defp fresh?(_, _), do: false

  defp ensure_map(m) when is_map(m), do: m
  defp ensure_map(_), do: %{}
end
