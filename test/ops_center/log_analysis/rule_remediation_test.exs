defmodule OpsCenter.LogAnalysis.RuleRemediationTest do
  @moduledoc """
  B-3223 — log-derived alerts need an owner. Scope decides it: a project goes
  to its coder, a declared host unit keeps its recovery note, and an unknown
  scope becomes a NAMED gap rather than a silent `owner: "none"`.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.ManagedService
  alias OpsCenter.Domain.RemediationCoverage
  alias OpsCenter.LogAnalysis.Finding
  alias OpsCenter.LogAnalysis.Registry, as: LogRegistry
  alias OpsCenter.LogAnalysis.Rule, as: LogRule

  defp finding(scope) do
    %Finding{
      rule_name: :error_rate_spike,
      scope_key: scope,
      severity: :warning,
      message: "log error spike",
      evidence: []
    }
  end

  test "an unknown scope is a named gap, never owner none" do
    r = LogRule.remediation_for(finding("some-unmapped-ident"))

    assert r.owner == :gap
    assert r.note =~ "some-unmapped-ident"
  end

  test "a declared host unit carries its recovery note" do
    {:ok, _} =
      ManagedService.upsert_by_name(
        %{
          name: "wedged.service",
          kind: :host_unit,
          hosts: ["server4"],
          criticality: :low,
          recovery: "systemctl restart wedged"
        },
        authorize?: false
      )

    r = LogRule.remediation_for(finding("wedged.service"))

    assert r.owner == :gap
    assert r.note =~ "systemctl restart wedged"
    assert r.note =~ "B-3220"
  end

  test "remediation_coverage lists every log rule with a real owner" do
    coverage = RemediationCoverage.coverage()
    by_type = Map.new(coverage["rules"], &{&1["alert_type"], &1})

    for mod <- LogRegistry.rules() do
      type = mod |> Module.split() |> List.last() |> Macro.underscore()
      assert by_type[type], "#{type} missing from remediation_coverage (B-3223)"
      refute by_type[type]["owner"] == "none"
    end
  end
end
