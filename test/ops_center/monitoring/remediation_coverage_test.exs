defmodule OpsCenter.Monitoring.RemediationCoverageTest do
  @moduledoc """
  B-1610 drift guard: every rule declares who remediates its alerts, and every
  agent-owned rule names an action the agent can actually take.

  A new rule that omits `remediation/0` inherits `owner: :none` and fails here.
  An `owner: :agent` rule whose action is neither an executable proposal tool
  (`Agent.Policy.executable_tools/0`) nor an the coding-agent service harness action
  (`Rule.harness_actions/0`) would route the agent to an action the executor
  refuses — it fails here instead.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Agent.Policy
  alias OpsCenter.Monitoring.Registry
  alias OpsCenter.Monitoring.Rule

  defp rule_modules do
    {:ok, mods} = :application.get_key(:ops_center, :modules)

    Enum.filter(mods, fn m ->
      match?(["OpsCenter", "Monitoring", "Rules", _], Module.split(m)) and
        Code.ensure_loaded?(m) and function_exported?(m, :route, 0)
    end)
  end

  test "the rule set is non-trivial and includes every registered rule" do
    mods = rule_modules()
    assert length(mods) > 50
    assert Registry.rules() -- mods == []
  end

  test "every rule declares a remediation owner" do
    undeclared =
      for mod <- rule_modules(),
          r = mod.remediation(),
          r.owner not in Rule.owners() or r.owner == :none,
          do: mod

    assert undeclared == [],
           "rules without a remediation owner (implement remediation/0): #{inspect(undeclared)}"
  end

  test "agent-owned rules name an action the agent can take" do
    actions = Policy.executable_tools() ++ Rule.harness_actions()

    bad =
      for mod <- rule_modules(),
          r = mod.remediation(),
          r.owner == :agent,
          r.action not in actions,
          do: {mod, r.action}

    assert bad == []
  end

  test "non-agent owners carry no action and every declaration explains itself" do
    for mod <- rule_modules() do
      r = mod.remediation()

      if r.owner != :agent,
        do: assert(is_nil(r.action), "#{inspect(mod)} has an action but is #{r.owner}")

      assert is_binary(r.note) and r.note != "", "#{inspect(mod)} remediation note is empty"
    end
  end

  test "the metadata shape is JSON-safe with string keys" do
    assert %{"owner" => "agent", "action" => "recycle_vm", "note" => note} =
             Rule.remediation_metadata(OpsCenter.Monitoring.Rules.SchemaMigrationsLagging)

    assert is_binary(note)

    assert %{"owner" => "human", "action" => nil} =
             Rule.remediation_metadata(OpsCenter.Monitoring.Rules.SshBruteForce)
  end

  test "the MCP coverage map counts every registered rule once" do
    %{"counts" => counts, "rules" => rules} = OpsCenter.Domain.RemediationCoverage.coverage()

    # B-3223: log rules raise alerts too, so they are in the map as well.
    expected = length(Registry.rules()) + length(OpsCenter.LogAnalysis.Registry.rules())
    assert length(rules) == expected
    assert counts |> Map.values() |> Enum.sum() == length(rules)
    refute Map.has_key?(counts, "none")

    assert %{"owner" => "agent", "action" => "recycle_vm"} =
             Enum.find(rules, &(&1["alert_type"] == "schema_migrations_lagging"))
  end
end
