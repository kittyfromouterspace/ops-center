defmodule OpsCenter.Monitoring.Rules.SshBruteForce do
  @moduledoc """
  Alert on SSH brute-force attack patterns.

  Tier escalation:
  - ≥5 failures/IP in 5min → notify
  - ≥20 failures/IP in 30min → page (sustained attack)

  Source: PeriodicScanner ssh_auth_scan (H5).
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Security tier."}

  @impl true
  def runbook_path, do: "ssh-brute-force.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "G"

  @impl true
  def shadow_until, do: ~U[2026-06-26 00:00:00Z]

  @impl true
  def remediation_hint do
    "Check fail2ban status: `fail2ban-client status sshd`. " <>
      "If the source IP is external, block via nftables: " <>
      "`nft add element inet filter blacklist { <IP> }`. " <>
      "Verify SSH is key-only (no password auth)."
  end

  @impl true
  def evaluate, do: []
end
