defmodule OpsCenter.Monitoring.Rules.DepOutdated do
  @moduledoc """
  B-058: one or more direct deps are ≥2 minor versions behind latest, and the
  snapshot is >14 days old.

  Info tier only — Discord notification, no page. Dedup key is (project, package_name)
  with a 14-day suppression window so this fires at most once per upgrade cycle.

  Like `DepVulnerable`, this is a marker module. Findings are produced by
  `DependencyFreshnessCheck` (daily 06:00 UTC), not by this rule's evaluate/0.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  # B-2318: per-package since the split, so the coding-agent service DepFixes folds a
  # project's outdated packages into its {project, dependencies} coder run —
  # every routine version change still waits for a human on /approvals.
  def remediation,
    do: %{
      owner: :agent,
      action: :coder_handoff,
      note:
        "the coding-agent service DepFixes: folded into the project's dependencies coder run; each routine bump human-approved, a human merges."
    }

  @impl true
  def runbook_path, do: "dependency-upgrade.md"

  # B-1071: EXPLICIT. The moduledoc has always said "Info tier only — Discord
  # notification, no page", but with no `route/0` override this inherited the
  # `:page` default and would have paged. Bounded by the 14-day per-(project,
  # package) suppression window described above.
  @impl true
  def route, do: :notify

  # Not shadowed — and in practice this stays quiet through the initial
  # rollout anyway: it requires a snapshot OLDER than 14 days, and switching
  # dependency capture on gives every project a brand-new one.
  @impl true
  def shadow_until, do: nil

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "Run `mix deps.update <dep>` locally, review the changelog, and push a commit " <>
      "to trigger a build with the updated lock file."
  end

  # Findings come from DependencyFreshnessCheck, never from the tick below. Without this the loop
  # resolves them by absence the moment they are raised.
  @impl true
  def job_fired?, do: true

  @impl true
  def evaluate, do: []
end
