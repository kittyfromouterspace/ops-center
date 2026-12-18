defmodule OpsCenter.Monitoring.Rules.HostCriticalEvent do
  @moduledoc """
  Pages when a CRITICAL host security event is received from Falco or PeriodicScanner.

  Triggers on: privilege escalation, kernel module loading, eBPF abuse,
  critical config file rename/delete, crypto miner detection.
  Out-of-band dispatch via AlertManager.submit_findings/1 (sub-second page delivery).
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Security tier: possible compromise."}

  @impl true
  def runbook_path, do: "host-critical-event.md"

  @impl true
  def route, do: :page

  @impl true
  def slo_id, do: "G"

  @impl true
  def shadow_until, do: ~U[2026-06-26 00:00:00Z]

  @impl true
  def remediation_hint do
    "Investigate host immediately. Check /var/log/auth.log, running processes, " <>
      "Falco timeline at #{OpsCenter.Site.public_url()}/security. " <>
      "If confirmed compromise: rotate credentials, isolate host, engage incident response."
  end

  @impl true
  def evaluate do
    []
  end
end
