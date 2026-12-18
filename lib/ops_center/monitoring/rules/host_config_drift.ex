defmodule OpsCenter.Monitoring.Rules.HostConfigDrift do
  @moduledoc """
  Notify when on-disk configuration diverges from the Ansible-declared reference.

  Source: PeriodicScanner config_drift_scan (H8).
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Needs Ansible (ansible_apply is forbidden to agents)."}

  @impl true
  def runbook_path, do: "host-config-drift.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "G"

  @impl true
  def shadow_until, do: ~U[2026-06-26 00:00:00Z]

  @impl true
  def remediation_hint do
    "Run `ansible-playbook site.yml --tags nftables,ssh,wireguard` to reconcile. " <>
      "If drift reappears, identify what is modifying the config outside Ansible."
  end

  @impl true
  def evaluate, do: []
end
