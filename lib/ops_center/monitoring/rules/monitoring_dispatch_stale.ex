defmodule OpsCenter.Monitoring.Rules.MonitoringDispatchStale do
  @moduledoc """
  B-447: the alert-dispatch path itself has gone silent — no full
  evaluate+dispatch completed within the deadman threshold.

  Like `ReconcilerSilent`, this module only provides the rule callbacks
  (runbook, route, hint) for findings emitted by a watchdog —
  `Monitoring.DispatchWatchdog` is the sole detection path, so the rule
  is NOT registered in `Monitoring.Registry` (the watchdog owns both
  detection and resolution via `dispatch_findings`/`resolve_alert_type`;
  full dispatch cannot resolve it because full dispatch being dead is
  the condition).
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Monitoring itself is dead."}

  @impl true
  def evaluate, do: []

  @impl true
  def runbook_path, do: "monitoring-dispatch-stale.md"

  @impl true
  def route, do: :page

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "No node is completing a full evaluate+dispatch. FIRST read the row the deadman keys on: " <>
      "`select dispatched_at, node_name, now() - dispatched_at as age from monitoring_dispatch_state`. " <>
      "A stale dispatched_at is genuine silence — check oban_jobs for MonitoringTick rows stuck " <>
      "executing/discarded (the B-447 hang signature) and rule_evaluate_timeout alerts naming a hanging rule. " <>
      "A FRESH dispatched_at means dispatch is fine and the watchdog is misreading it (a bug — that was B-875); " <>
      "if the row is stale but ticks are running, the write is failing, so grep the logs for " <>
      "'dispatch completed but recording it failed'. Which node ran the tick is irrelevant (B-831/B-875) — " <>
      "alternating node_name is normal."
  end
end
