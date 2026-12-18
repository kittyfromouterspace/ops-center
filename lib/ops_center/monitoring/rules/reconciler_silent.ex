defmodule OpsCenter.Monitoring.Rules.ReconcilerSilent do
  @moduledoc """
  Alert 3 from the proposal: **The reconciler loop has stopped producing
  decisions.**

  ## Detection

  This rule module provides callbacks (runbook_path, slo_id, etc.) used
  by `Monitoring.ReconcilerWatchdog` when it emits findings. The watchdog
  subscribes to telemetry events for faster detection — it is the sole
  detection path for alert 3, replacing the DB-polling approach.

  The rule is NOT registered in `Monitoring.Registry` — the watchdog
  submits findings directly to `AlertManager`, avoiding duplicate alerts
  from two detection paths.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "The control plane is dead; nothing inside it can act."}

  @impl true
  def evaluate, do: []

  @impl true
  def runbook_path, do: "reconciler-silent.md"

  @impl true
  def slo_id, do: "D"

  @impl true
  def remediation_hint do
    "The control plane itself is dead. Check if the Reconciler.Loop GenServer crashed — " <>
      "look at logs for DB pool exhaustion or pattern-match crashes. Restart OpsCenter on the leader node."
  end
end
