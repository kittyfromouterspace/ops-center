defmodule OpsCenter.Monitoring.Rules.GuestPathOpenTest do
  @moduledoc """
  B-2723 (H11): a should-be-closed guest-isolation path SUCCEEDING is a state,
  not an instant — its page must survive the monitoring tick and stay open
  while the path stays open.

  Same contract as `UnexpectedPublicPortTest` (B-2723 step 2) and
  `VmSandboxRegressionTest` (B-2753): the registry default
  (`HostCriticalEvent`) resolves its alerts on the next tick, which turned a
  state into a 3-second page on the first live run of that pattern.
  """

  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Registry
  alias OpsCenter.Monitoring.Rules.GuestPathOpen
  alias OpsCenter.Monitoring.Runbooks
  alias OpsCenter.Security.EventHandler

  require Ash.Query

  defp finding do
    %Finding{
      rule_module: GuestPathOpen,
      scope_key: "server5",
      severity: :critical,
      message:
        "GUEST PATH OPEN on server5: guest blog-6a4c3b83fc6e CONNECTED to " <>
          "172.20.5.1:9200 — a should-be-closed guest-isolation path succeeded",
      metadata: %{
        "source" => "guest_path_canary",
        "rule" => "guest_path_open",
        "host" => "server5",
        "vm" => "blog-6a4c3b83fc6e",
        "target" => "172.20.5.1:9200",
        "outcome" => "OPEN"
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

    [alert] = alerts_for("server5", :guest_path_open)
    assert alert.status == :active
    assert alert.severity == :critical
    assert alert.category == :security
    assert alert.metadata["rule_module"] == to_string(GuestPathOpen)
    assert alert.metadata["vm"] == "blog-6a4c3b83fc6e"
  end

  test "an empty dispatch does NOT resolve it (event-sourced, not registry-resolved)" do
    :ok = Monitoring.dispatch_findings([finding()])
    :ok = Monitoring.dispatch([])

    assert [%{status: :active}] = alerts_for("server5", :guest_path_open)
  end

  test "the rule is deliberately absent from the Registry" do
    refute GuestPathOpen in Registry.rules()
  end

  test "the event mapping selects this module over the severity default" do
    assert EventHandler.rule_module_for("guest_path_open") == GuestPathOpen
  end

  test "the TTL outlives many canary cycles (canary fires every 5 minutes)" do
    assert GuestPathOpen.event_ttl_ms() > to_timeout(hour: 1) - 1
    # 1 h TTL vs a 5-min cadence: the alert stays open across ~12 cycles while
    # the path stays open, and ages out ~1 h after it closes.
    assert GuestPathOpen.event_ttl_ms() == to_timeout(hour: 1)
  end

  test "page tier with an existing runbook" do
    assert GuestPathOpen.route() == :page
    assert GuestPathOpen.remediation().owner == :human
    assert GuestPathOpen.runbook_path() == "guest-path-open.md"

    runbook_dir = Runbooks.dir()
    assert Runbooks.exists?(GuestPathOpen.runbook_path(), runbook_dir)
  end
end
