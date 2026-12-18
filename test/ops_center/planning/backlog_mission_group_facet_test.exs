defmodule OpsCenter.Planning.BacklogMissionGroupFacetTest do
  @moduledoc "B-311: backlog search mission_group facet (transitive via project membership)."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogItem

  defp create_item(number, attrs, project_slugs) do
    params =
      Map.merge(
        %{
          number: number,
          title: "t #{number}",
          impact: 3,
          complexity: 2,
          project_slugs: project_slugs
        },
        attrs
      )

    BacklogItem
    |> Ash.Changeset.for_create(:create, params, authorize?: false)
    |> Ash.create!()
  end

  defp search(args) do
    BacklogItem
    |> Ash.Query.for_read(:search, args)
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.number)
  end

  test "mission_group facet returns tickets linked (via projects) to a mission in that family" do
    n = System.unique_integer([:positive])
    fam = "famz#{n}"

    grouped = Factory.create!(:project, %{slug: "a#{n}", mission_group: fam})
    ungrouped = Factory.create!(:project, %{slug: "b#{n}"})

    in_fam = create_item("B-#{9000 + n}", %{}, [grouped.slug])
    out_fam = create_item("B-#{9100 + n}", %{}, [ungrouped.slug])
    no_project = create_item("B-#{9200 + n}", %{family: "epic#{n}"}, [])

    numbers = search(%{mission_group: fam})
    assert in_fam.number in numbers
    refute out_fam.number in numbers
    refute no_project.number in numbers
  end

  test "epic family facet and mission_group facet are independently selectable" do
    n = System.unique_integer([:positive])
    fam = "famz#{n}"
    epic = "epic#{n}"

    project = Factory.create!(:project, %{slug: "a#{n}", mission_group: fam})

    fam_item = create_item("B-#{9300 + n}", %{}, [project.slug])
    epic_item = create_item("B-#{9400 + n}", %{family: epic}, [])

    # family facet (epic on the ticket) — independent of mission_group
    by_epic = search(%{family: epic})
    assert epic_item.number in by_epic
    refute fam_item.number in by_epic

    # mission_group facet (transitive via projects) — independent of family
    by_group = search(%{mission_group: fam})
    assert fam_item.number in by_group
    refute epic_item.number in by_group
  end
end
