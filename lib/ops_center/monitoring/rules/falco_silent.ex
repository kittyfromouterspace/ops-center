defmodule OpsCenter.Monitoring.Rules.FalcoSilent do
  @moduledoc """
  Notify when no Falco events have been received for ≥5 minutes.

  Falco normally sends a steady stream of events (even low-priority ones).
  Silence means either Falco is down, its HTTP output is misconfigured,
  or Fusebox's /falco/events route is not responding.

  Source: absence of events (detected by SecurityEventHandler tracking
  last_falco_event_at timestamp).
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Security tier: the detector itself is blind."}

  @impl true
  def runbook_path, do: "falco-silent.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "G"

  @impl true
  def shadow_until, do: ~U[2026-06-26 00:00:00Z]

  @impl true
  def remediation_hint do
    "Check `systemctl status falco` on the host. Verify HTTP output config " <>
      "at /etc/falco/falco.yaml points to http://127.0.0.1:9090/falco/events. " <>
      "Check `fusebox-ctl logs` for HTTP errors on the /falco/events route."
  end

  @impl true
  def evaluate, do: []
end
