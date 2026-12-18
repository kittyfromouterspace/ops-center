defmodule OpsCenter.MissionControlGroupTest do
  @moduledoc "B-310: group_summaries collapses families with a worst-member rollup pill."
  use ExUnit.Case, async: true

  alias OpsCenter.MissionControl

  defp summary(slug, group, pill) do
    %{
      project: %{slug: slug, name: slug, mission_group: group},
      pill: pill,
      replica_count: 0,
      intent: nil,
      states: [],
      last_updated_at: ~U[2026-06-21 00:00:00Z]
    }
  end

  test "collapses a family to one group row (worst-member pill + count) and keeps ungrouped flat" do
    rows =
      MissionControl.group_summaries([
        summary("example_app", "example_app", :ok),
        summary("example_app_ingest", "example_app", :down),
        summary("blog", nil, :ok)
      ])

    group = Enum.find(rows, &(&1.kind == :group))
    assert group.family == "example_app"
    assert group.name == "Example App"
    assert group.pill == :down
    assert group.count == 2
    assert length(group.members) == 2

    assert Enum.any?(rows, &(&1.kind == :mission and &1.summary.project.slug == "blog"))

    # interleaved sort: worst-state first — the :down group precedes the :ok mission.
    assert hd(rows).kind == :group
  end

  test "no groups → all rows are missions" do
    rows =
      MissionControl.group_summaries([summary("blog", nil, :ok), summary("app_c", nil, :warn)])

    assert Enum.all?(rows, &(&1.kind == :mission))
    # worst-state-first: :warn before :ok
    assert hd(rows).summary.project.slug == "app_c"
  end
end
