defmodule OpsCenter.Domain.LogFindingPublicFieldsTest do
  use ExUnit.Case, async: true

  alias Ash.Resource.Info
  alias OpsCenter.Domain.LogFinding

  # The list_log_findings MCP tool returns and filters only PUBLIC attributes.
  # With only `category` public, agents got findings with no rule, scope,
  # message or diagnosis, and filters on rule_name/scope_key/severity failed.
  test "the diagnostic fields an agent needs are public" do
    public =
      LogFinding |> Info.public_attributes() |> Enum.map(& &1.name)

    for f <-
          ~w(rule_name scope_key severity status message agent_context metadata detected_at category)a do
      assert f in public, "#{f} must be public for list_log_findings"
    end
  end

  test "raw log evidence stays private" do
    public =
      LogFinding |> Info.public_attributes() |> Enum.map(& &1.name)

    refute :evidence in public
    refute :stack_context in public
  end
end
