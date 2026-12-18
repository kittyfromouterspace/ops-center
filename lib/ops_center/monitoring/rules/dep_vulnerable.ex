defmodule OpsCenter.Monitoring.Rules.DepVulnerable do
  @moduledoc """
  B-058: active security advisory against a dep version currently running in production.

  Notify tier (B-1071 made that explicit — it had been inheriting the `:page`
  default, which contradicted its own documentation).

  Findings are submitted directly by `DepPackageChecker` (within 24h of a new
  advisory appearing on hex.pm) and by `DependencyFreshnessCheck` (daily summary).
  This rule module is a marker for the alert registry — it does not produce
  findings on its own evaluation tick so as not to re-alert on every monitoring
  cycle. The daily `DependencyFreshnessCheck` is the persistent re-fire path.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :agent,
      action: :coder_handoff,
      note: "the coding-agent service DepFixes: one budgeted coder PR per project; a human merges."
    }

  @impl true
  def runbook_path, do: "dependency-vulnerability.md"

  # B-1071: EXPLICIT, because the default is `:page` and this rule never
  # overrode it — so every advisory would have woken someone at 3am for
  # something whose only remedy is a scheduled build.
  #
  # `DependencyFreshnessCheck`'s docstring described this as "notify; page if
  # critical". Routing is per-RULE, not per-severity — `Monitoring.rule_tier/2`
  # is `if shadow, do: :dashboard, else: rule_module.route()` and consults
  # nothing about the finding. So that behaviour was never expressible. The
  # severity field still marks criticals (`cvss_rating == "critical"`), and they
  # are visibly critical in the alert; they just do not page.
  @impl true
  def route, do: :notify

  # Deliberately NOT shadowed. The usual M12 shadow week exists to find out
  # whether a rule is noisy before it can wake anyone — but this one fires only
  # when a build produces a new dependency snapshot, so the volume is bounded by
  # how many builds we choose to run, and the whole point of switching it on is
  # to see the real advisory backlog and clear it.
  @impl true
  def shadow_until, do: nil

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "Update the affected dependency to a version past the patched range. " <>
      "Check the advisory link for fix instructions. " <>
      "Trigger a new build to pull the patched version into production."
  end

  # Findings come from DepPackageChecker / DependencyFreshnessCheck, never from the tick below. Without this the loop
  # resolves them by absence the moment they are raised.
  @impl true
  def job_fired?, do: true

  @impl true
  def evaluate, do: []
end
