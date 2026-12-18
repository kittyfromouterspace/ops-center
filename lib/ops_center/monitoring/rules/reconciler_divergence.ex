defmodule OpsCenter.Monitoring.Rules.ReconcilerDivergence do
  @moduledoc """
  Alert from Manifest §5.1 #14: **The reactive Loop and the Oban
  ShadowRun reconciler paths persistently disagree on what decision to
  make for a project-server pair.**

  ## Detection

  This rule module provides callbacks used by
  `Monitoring.ReconcilerDivergenceDetector` when it emits findings. The
  detector subscribes to telemetry events from both sources and compares
  decisions — it is the sole detection path for this alert.

  The rule is NOT registered in `Monitoring.Registry` — the detector
  submits findings directly to `AlertManager`.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :converger,
      action: nil,
      note: "Both reconciler paths re-derive from the DB each tick; a persistent divergence is a code bug for a human."
    }

  @impl true
  def evaluate, do: []

  @impl true
  def runbook_path, do: "reconciler-divergence.md"

  @impl true
  def slo_id, do: "D"

  @impl true
  def remediation_hint do
    "One of the two reconciler paths is making a decision the other does not agree with. " <>
      "Check logs for the divergence details (project_id, server_id, loop decision, shadow " <>
      "decision). Investigate why one path sees a different state — stale DB read, process " <>
      "crashes, or Oban queue backlog are the most common causes. Restarting the Loop " <>
      "GenServer or replaying the ShadowRun job usually fixes it."
  end
end
