defmodule OpsCenter.Monitoring.NotifyTierSeverityTest do
  @moduledoc """
  B-1432 — a critical advisory must not be displayed as a warning.

  `severity_for_tier(:notify, _declared)` returned `:warning` unconditionally,
  so every notify-tier finding rendered identically regardless of how bad it
  was. On 2026-09-07 that put an ash_authentication OAuth2/OIDC ACCOUNT
  TAKEOVER (GHSA-777c-2fxx-qr28, CVSS critical) into a board of ~100 rows all
  labelled `warning`, with its real rating reachable only via
  `metadata.cvss_rating`. Anyone triaging by severity would have walked past it.

  Severity is display, ordering and the Discord colour. It does NOT decide who
  gets woken — that is the rule's tier, and DepVulnerable is still `:notify`.
  So carrying the true rating through adds no paging noise.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.DepVulnerable

  defp finding(severity, scope_key) do
    %Finding{
      rule_module: DepVulnerable,
      scope_key: scope_key,
      severity: severity,
      message: "test advisory"
    }
  end

  defp severity_of(service_name) do
    {:ok, alerts} = Alert.active(authorize?: false)

    alerts
    |> Enum.find(&(&1.service_name == service_name))
    |> case do
      nil -> nil
      alert -> alert.severity
    end
  end

  test "a critical advisory reaches the board as :critical, not :warning" do
    Monitoring.dispatch_findings([finding(:critical, "blog/ash_authentication@4.13.7")])

    assert severity_of("blog/ash_authentication@4.13.7") == :critical,
           "a notify-tier critical was flattened to warning — the B-1432 signature"
  end

  test "a warning advisory is still a warning" do
    Monitoring.dispatch_findings([finding(:warning, "blog/mint@1.9.3")])

    assert severity_of("blog/mint@1.9.3") == :warning
  end

  test "a low-rated advisory reaches the board as :info" do
    # So the genuinely trivial ones can be told apart from the rest, rather
    # than every row looking equally urgent.
    Monitoring.dispatch_findings([finding(:info, "other_app/quill@2.0.3")])

    assert severity_of("other_app/quill@2.0.3") == :info
  end

  test "distinct severities coexist, so the board can be ordered by urgency" do
    Monitoring.dispatch_findings([
      finding(:critical, "blog/tar@7.4.3"),
      finding(:warning, "blog/cowlib@2.19.0"),
      finding(:info, "blog/picomatch@2.3.1")
    ])

    assert severity_of("blog/tar@7.4.3") == :critical
    assert severity_of("blog/cowlib@2.19.0") == :warning
    assert severity_of("blog/picomatch@2.3.1") == :info
  end
end
