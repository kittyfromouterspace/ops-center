defmodule OpsCenter.Monitoring.Rules.VmSandboxRegressionTest do
  @moduledoc """
  B-2753: a VMM outside the declared sandbox posture is a STATE, not an
  instant — its page must survive the monitoring tick and stay open while the
  offending process runs.

  Same contract as `UnexpectedPublicPortTest` (B-2723): the registry default
  (`HostCriticalEvent`) resolves its alerts on the next tick, which turned a
  live state into a 3-second page. These tests pin that the dedicated module
  is event-sourced, unregistered, page-tier, and ages out on a TTL that
  outlives many guard cycles.
  """

  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Registry
  alias OpsCenter.Monitoring.Rules.VmSandboxRegression
  alias OpsCenter.Monitoring.Runbooks
  alias OpsCenter.Security.EventHandler

  require Ash.Query

  defp finding do
    %Finding{
      rule_module: VmSandboxRegression,
      scope_key: "server5",
      severity: :critical,
      message:
        "Firecracker sandbox regression on server5 for VM blog-6a4c3b83fc6e: " <>
          "NoNewPrivileges is off (sandboxed posture requires it)",
      metadata: %{
        "source" => "fc_sandbox_guard",
        "rule" => "vm_sandbox_regression",
        "host" => "server5",
        "pid" => "12345",
        "vm" => "blog-6a4c3b83fc6e",
        "uid" => "0",
        "cap_eff" => "0",
        "nnp" => "0"
      }
    }
  end

  defp alerts_for(service_name, alert_type) do
    Alert
    |> Ash.Query.filter(service_name == ^service_name and alert_type == ^alert_type)
    |> Ash.read!(authorize?: false)
  end

  test "a finding creates an ACTIVE page-tier security alert" do
    :ok = Monitoring.dispatch_findings([finding()])

    [alert] = alerts_for("server5", :vm_sandbox_regression)
    assert alert.status == :active
    assert alert.severity == :critical
    assert alert.category == :security
    assert alert.metadata["rule_module"] == to_string(VmSandboxRegression)
    assert alert.metadata["vm"] == "blog-6a4c3b83fc6e"
  end

  test "an empty dispatch does NOT resolve it (event-sourced, not registry-resolved)" do
    :ok = Monitoring.dispatch_findings([finding()])
    :ok = Monitoring.dispatch([])

    assert [%{status: :active}] = alerts_for("server5", :vm_sandbox_regression)
  end

  test "the rule is deliberately absent from the Registry" do
    refute VmSandboxRegression in Registry.rules()
  end

  test "the event mapping selects this module over the severity default" do
    assert EventHandler.rule_module_for("vm_sandbox_regression") == VmSandboxRegression
  end

  test "the TTL outlives many guard cycles (guard fires every 2 minutes)" do
    assert VmSandboxRegression.event_ttl_ms() > to_timeout(hour: 1)
  end

  test "page tier with an existing runbook" do
    assert VmSandboxRegression.route() == :page
    assert VmSandboxRegression.remediation().owner == :human
    assert VmSandboxRegression.runbook_path() == "vm-sandbox-regression.md"

    runbook_dir = Runbooks.dir()
    assert Runbooks.exists?(VmSandboxRegression.runbook_path(), runbook_dir)
  end
end
