defmodule OpsCenter.Monitoring.CategoryCoverageTest do
  @moduledoc """
  Every alert type has a category, and every category it names exists.

  An unmapped type does not crash the alert path — it falls back to
  `:platform`, which is admin-only — so without this test a new rule would
  quietly vanish from every project member's feed and every agent's batch.
  When you add a rule, add its alert type to `OpsCenter.Monitoring.Category`.
  """
  use ExUnit.Case, async: true

  alias Ash.Resource.Info
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring.Category

  defp alert_types do
    Alert
    |> Info.attribute(:alert_type)
    |> Map.fetch!(:constraints)
    |> Keyword.fetch!(:one_of)
  end

  test "every Alert.alert_type has a category" do
    missing = Enum.reject(alert_types(), &Map.has_key?(Category.table(), &1))

    assert missing == [],
           "add these alert types to OpsCenter.Monitoring.Category: #{inspect(missing)}"
  end

  test "the table names no alert type the Alert enum does not have" do
    stale = Map.keys(Category.table()) -- alert_types()
    assert stale == [], "these Category entries name no alert type: #{inspect(stale)}"
  end

  test "every mapped category is a declared category" do
    unknown = Category.table() |> Map.values() |> Enum.uniq() |> Kernel.--(Category.all())
    assert unknown == []
  end

  test "Alert.category accepts exactly the declared categories" do
    one_of =
      Alert
      |> Info.attribute(:category)
      |> Map.fetch!(:constraints)
      |> Keyword.fetch!(:one_of)

    assert one_of == Category.all()
  end

  test "the agent batching case: dependency alerts share one category" do
    assert Category.for_alert_type(:dep_outdated) == :dependencies
    assert Category.for_alert_type(:dep_vulnerable) == :dependencies
    assert Category.for_alert_type(:major_version_available) == :dependencies
  end

  test "an unknown type falls back to :platform instead of failing the upsert" do
    assert Category.for_alert_type(:not_a_real_type) == :platform
  end
end
