defmodule OpsCenter.Monitoring.AlertTypeCoverageTest do
  @moduledoc """
  B-073 drift guard.

  `OpsCenter.Monitoring.alert_type/1` derives an Alert's `alert_type` from a
  rule module's short name (`Module.split |> List.last |> Macro.underscore`).
  If that derived atom isn't in `Alert.alert_type`'s `one_of`, the
  `upsert_for_service` changeset fails with `InvalidAttribute` — the alert is
  silently dropped and the failure spams the log every monitoring tick. The
  entire host-security (B-034) surface was being dropped this way, plus
  `:ha_proxy_down` (note: `HAProxyDown` underscores to `ha_proxy_down`, NOT
  `haproxy_down`).

  This test fails if any monitoring Rule's derived alert_type is missing from
  the enum. When you add or rename a rule, add the matching atom to
  `OpsCenter.Domain.Alert`'s `alert_type` `one_of`.
  """
  use ExUnit.Case, async: true

  # Mirror the production derivation in OpsCenter.Monitoring.alert_type/1.
  defp derived_alert_type(mod) do
    mod |> Module.split() |> List.last() |> Macro.underscore() |> String.to_atom()
  end

  defp rule_modules do
    {:ok, mods} = :application.get_key(:ops_center, :modules)

    Enum.filter(mods, fn m ->
      match?(["OpsCenter", "Monitoring", "Rules", _], Module.split(m)) and
        Code.ensure_loaded?(m) and function_exported?(m, :route, 0)
    end)
  end

  defp allowed_alert_types do
    OpsCenter.Domain.Alert
    |> Ash.Resource.Info.attribute(:alert_type)
    |> Map.fetch!(:constraints)
    |> Keyword.fetch!(:one_of)
    |> MapSet.new()
  end

  test "every monitoring Rule's derived alert_type is allowed by Alert.alert_type" do
    allowed = allowed_alert_types()

    rules = rule_modules()
    assert rules != [], "found no OpsCenter.Monitoring.Rules.* modules — test wiring is broken"

    missing =
      for mod <- rules,
          type = derived_alert_type(mod),
          not MapSet.member?(allowed, type),
          do: {mod, type}

    assert missing == [],
           "These rule alert_types are not in Alert.alert_type's one_of " <>
             "(add them, or their alerts are silently dropped): #{inspect(missing)}"
  end

  # B-1967: `LogAnalysis.Scanner` escalates findings through the same
  # `Monitoring` upsert, so log rules derive their alert_type the same way.
  # They were outside this test and every escalation was rejected for weeks.
  test "every log-analysis rule's derived alert_type is allowed by Alert.alert_type" do
    allowed = allowed_alert_types()
    rules = OpsCenter.LogAnalysis.Registry.rules()
    # length/1 rather than `!= []`: set-theoretic inference knows this list is
    # non-empty, and comparing disjoint types is a hard error under the gate.
    assert length(rules) > 0

    missing =
      for mod <- rules,
          type = derived_alert_type(mod),
          not MapSet.member?(allowed, type),
          do: {mod, type}

    assert missing == [],
           "These log-analysis alert_types are not in Alert.alert_type's one_of: #{inspect(missing)}"

    # The derived type must be the rule's own name, or the Alert and the
    # LogFinding would disagree about what fired.
    for mod <- rules, do: assert(derived_alert_type(mod) == mod.rule_name())
  end
end
