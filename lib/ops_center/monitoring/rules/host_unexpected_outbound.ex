defmodule OpsCenter.Monitoring.Rules.HostUnexpectedOutbound do
  @moduledoc """
  Notify when an unexpected outbound network connection is detected from a host.

  Source: PeriodicScanner network_scan (H4) or Falco unexpected_host_outbound.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Security tier."}

  @impl true
  def runbook_path, do: "host-unexpected-outbound.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "G"

  @impl true
  def shadow_until, do: ~U[2026-06-26 00:00:00Z]

  @impl true
  def remediation_hint do
    "Identify the destination IP. Check if a new legitimate dependency or service " <>
      "was added. If not, investigate the process making the connection."
  end

  @impl true
  def evaluate, do: []
end
