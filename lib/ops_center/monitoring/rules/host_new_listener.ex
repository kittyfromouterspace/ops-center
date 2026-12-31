defmodule OpsCenter.Monitoring.Rules.HostNewListener do
  @moduledoc """
  Notify when an unexpected listening socket is detected on a host.

  Source: PeriodicScanner network_scan (H10).
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Security tier."}

  @impl true
  def runbook_path, do: "host-new-listener.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "G"

  @impl true
  def shadow_until, do: ~U[2026-06-26 00:00:00Z]

  @impl true
  def remediation_hint do
    "Identify the process listening on the port: `ss -tnlp | grep <port>`. " <>
      "A listener of a shipped host service (SQL, Redis, Mailpit) is expected once the " <>
      "fusebox role has run with that service enabled in the inventory. Anything else " <>
      "legitimate: add the port to fusebox_expected_listener_ports_extra and run the " <>
      "fusebox role. " <>
      "If not, investigate and stop the process."
  end

  @impl true
  def evaluate, do: []
end
