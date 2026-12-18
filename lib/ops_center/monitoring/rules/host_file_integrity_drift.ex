defmodule OpsCenter.Monitoring.Rules.HostFileIntegrityDrift do
  @moduledoc """
  Notify when a critical file's integrity baseline changes on a host.

  Source: PeriodicScanner file_integrity_scan (H2) or Falco critical_config_write.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Security tier."}

  @impl true
  def runbook_path, do: "host-file-integrity-drift.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "G"

  @impl true
  def shadow_until, do: ~U[2026-06-26 00:00:00Z]

  @impl true
  def remediation_hint do
    "Verify the change was Ansible-driven. If not, investigate who/what modified the file. " <>
      "If legitimate, the FIM baseline will self-update on the next scan."
  end

  @impl true
  def evaluate, do: []
end
