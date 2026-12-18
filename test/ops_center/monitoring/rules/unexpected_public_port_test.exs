defmodule OpsCenter.Monitoring.Rules.UnexpectedPublicPortTest do
  @moduledoc """
  B-2723 (H11): the external port scan's page must behave like a STATE, not an
  instant.

  The first live run (2026-11-15) went through the `HostCriticalEvent` default
  and proved that wrong: that rule is registry-registered, so the dispatch
  sweep resolved the alert on the next tick — a port that stays open produced a
  3-second page and an instantly-green board. These tests pin the contract the
  dedicated module was written for:

    * a finding creates an ACTIVE, page-tier alert under
      `alert_type: :unexpected_public_port`,
    * an empty dispatch does NOT resolve it (event-sourced rules are not
      registry-resolved — see `Rule.job_fired?/0` / `HostSecurityWarning`),
    * the event mapping in `Security.EventHandler` selects THIS module,
    * the TTL outlives at least two scan cadences, so the alert stays open
      while the port stays open across the 6 h cycles.
  """

  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Registry
  alias OpsCenter.Monitoring.Rules.UnexpectedPublicPort
  alias OpsCenter.Monitoring.Runbooks
  alias OpsCenter.Security.EventHandler

  require Ash.Query

  defp finding do
    %Finding{
      rule_module: UnexpectedPublicPort,
      scope_key: "server4",
      severity: :critical,
      message:
        "UNEXPECTED PUBLIC PORT(S) open on server4 (203.0.113.128): 8080/tcp. " <>
          "External allowlist is only: 22, 80, 443",
      metadata: %{
        "source" => "external_port_scan",
        "rule" => "unexpected_public_port",
        "host" => "server4",
        "ip" => "203.0.113.128",
        "unexpected_ports" => " 8080/tcp",
        "allowed_tcp_ports" => "22,80,443"
      }
    }
  end

  defp alerts_for(service_name, alert_type) do
    Alert
    |> Ash.Query.filter(service_name == ^service_name and alert_type == ^alert_type)
    |> Ash.read!(authorize?: false)
  end

  test "a finding creates an ACTIVE page-tier alert" do
    :ok = Monitoring.dispatch_findings([finding()])

    [alert] = alerts_for("server4", :unexpected_public_port)
    assert alert.status == :active
    assert alert.severity == :critical
    assert alert.category == :security
    assert alert.metadata["rule_module"] == to_string(UnexpectedPublicPort)
    assert alert.metadata["ip"] == "203.0.113.128"
  end

  test "an empty dispatch does NOT resolve it (event-sourced, not registry-resolved)" do
    :ok = Monitoring.dispatch_findings([finding()])
    :ok = Monitoring.dispatch([])

    assert [%{status: :active}] = alerts_for("server4", :unexpected_public_port)
  end

  test "the rule is deliberately absent from the Registry" do
    # Its evaluate/0 returns [] on purpose; registry membership would make the
    # dispatch sweep resolve its alerts between scan cycles (the exact bug the
    # first live run exposed through the HostCriticalEvent default).
    refute UnexpectedPublicPort in Registry.rules()
  end

  test "the event mapping selects this module over the severity default" do
    assert EventHandler.rule_module_for("unexpected_public_port") == UnexpectedPublicPort
  end

  test "the TTL outlives two full scan cadences" do
    # The scan fires every 6h. A port that stays open is re-reported every
    # cycle, refreshing the alert; the TTL must not expire between cycles.
    cadence = to_timeout(hour: 6)
    assert UnexpectedPublicPort.event_ttl_ms() > 2 * cadence
  end

  test "page tier with a security runbook that exists" do
    assert UnexpectedPublicPort.route() == :page
    assert UnexpectedPublicPort.remediation().owner == :human
    assert UnexpectedPublicPort.runbook_path() == "public-exposure.md"

    runbook_dir = Runbooks.dir()
    assert Runbooks.exists?(UnexpectedPublicPort.runbook_path(), runbook_dir)
  end
end
