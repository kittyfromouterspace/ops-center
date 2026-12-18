defmodule OpsCenter.Monitoring.Rules.HostVulnerable do
  @moduledoc """
  B-1434: a distro security advisory (Ubuntu USN, Debian DSA/DLA — B-2728) against a package installed on a HOST.

  Distinct from `DepVulnerable`, which covers application dependencies (Hex,
  npm) and guest-OS packages (Alpine), all of which are scoped to a project.
  Host packages belong to a SERVER, not a project, so they get their own rule
  rather than a fourth key shape inside DepVulnerable's namespace.

  That separation is not cosmetic. B-1430 gave `DependencyFreshnessCheck` the
  right to resolve DepVulnerable alerts by absence, fenced to the scope keys it
  owns. A host key living under the same alert_type would either be resolved by
  a sweep that never looked at hosts, or — as happened to DepPackageChecker's
  bare keys before B-1435 — be permanently unresolvable. A separate rule makes
  ownership unambiguous: `HostPackageScan` raises these and `HostPackageScan`
  resolves them.

  Notify tier. A host CVE is remediated by an apt upgrade on a maintenance
  window, not at 3am — and for the ESM-pocket ones it cannot be remediated at
  all without an Ubuntu Pro subscription, so paging would be actively wrong.
  Severity still carries the real CVSS band (B-1432), so a critical is visible
  at a glance without waking anyone.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :agent,
      action: :apply_host_updates,
      note: "Dry run, then apply, one host at a time (B-1571). ESM-only fixes are a human finding."
    }

  # B-3222: an ESM-only advisory has no apt-installable fix. Leaving the
  # rule-level owner as :agent put these in the agent's `owned_only` work batch
  # every tick while the situation layer correctly called them needs_human.
  @impl true
  def remediation_for(%{metadata: %{"esm_only" => true}} = finding) do
    %{
      owner: :human,
      action: nil,
      note:
        "ESM/Ubuntu Pro only (#{Map.get(finding.metadata, "package", "package")}): " <>
          "enable Ubuntu Pro, remove the package, or waive the advisory. " <>
          "A plain apt upgrade cannot install the +esmN fix."
    }
  end

  def remediation_for(_finding), do: nil

  # The agent's apply_host_updates loop closes these on its own: 25 of the 30
  # raised 2026-10-07..21 resolved within 2 h, and each still sent a message.
  # Hold for 3 h, so a human hears only about the ones the agent did not close
  # (ESM-only fixes, an unreachable host). `:critical` advisories notify at once.
  @impl true
  def notify_grace_seconds, do: 3 * 3600

  @impl true
  def runbook_path, do: "host-vulnerable.md"

  @impl true
  def route, do: :notify

  # Not shadowed. The volume is bounded by Canonical's release cadence, and the
  # first real run across the fleet produced six alerts total — there is no
  # noise risk to discover, and the point of switching it on is to see the
  # backlog.
  @impl true
  def shadow_until, do: nil

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "Run `apt update && apt upgrade` on the affected host, then verify with " <>
      "`dpkg-query -W -f='${source:Package}|${source:Version}\\n' <package>`. " <>
      "If the fixed version carries an `+esmN` suffix the fix ships only via " <>
      "Ubuntu Pro — a plain apt upgrade cannot install it and the host needs " <>
      "an attached subscription."
  end

  # Findings come from `HostPackageScan`, never from the tick below. Without
  # this the monitoring loop resolves them by absence the moment they are
  # raised (B-1071).
  @impl true
  def job_fired?, do: true

  @impl true
  def evaluate, do: []
end
