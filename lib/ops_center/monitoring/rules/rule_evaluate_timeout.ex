defmodule OpsCenter.Monitoring.Rules.RuleEvaluateTimeout do
  @moduledoc """
  B-447: a monitoring rule's `evaluate/0` exceeded its time budget and
  was killed by `Monitoring.evaluate_rules/2`.

  This module never detects anything itself — `evaluate/0` returns `[]`.
  Findings of this type are injected by the evaluation engine when a
  rule times out, scoped per offending rule (`scope_key` = the rule's
  short name), so two hanging rules raise two alerts.

  It IS registered in `Monitoring.Registry` (unlike `ReconcilerSilent`):
  registration is what lets the full-dispatch resolve path clear the
  alert on the first tick where the rule stops timing out — the injected
  finding disappears from the tick's finding set and `dispatch/1`
  resolves it.

  Why this matters: a timed-out rule is a monitoring blind spot — the
  conditions it watches are NOT being evaluated. Before B-447 a single
  hanging rule (DiskHigh's unbounded metrics read) silently killed all
  alert evaluation for a week.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "A rule's code needs fixing."}

  # One killed tick is one minute of blindness, usually a shared slow moment
  # (2026-10-15 19:30 and 10-19 04:54 each killed two unrelated rules at once,
  # all clear a minute later). A rule that stays blind for 5 min is the alert.
  @impl true
  def notify_grace_seconds, do: 300

  @impl true
  def evaluate, do: []

  @impl true
  def runbook_path, do: "rule-evaluate-timeout.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "The named rule's evaluate/0 blocked past its budget and was killed; its alerts are blind until fixed. " <>
      "Look for an unbounded DB read (the B-447 DiskHigh class: full-table Ash.read) or an un-timeouted " <>
      "HTTP/RPC call inside the rule. The rest of the tick still evaluated."
  end
end
