defmodule OpsCenter.ControlPlane.Changes.MaterializeCompositionAfterProjectTest do
  @moduledoc """
  The composition → Placement materialization hook: `Placements.resources/3`
  (the actuator's sizing source) reads the materialized ROW, so a composition
  edit must write rows at edit time — the 2026-10-10 compute-VM resize only
  took effect after a hand-run `Composition.apply_plan/1`.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Placement
  alias OpsCenter.Factory

  require Ash.Query

  defp slug, do: "m-#{System.unique_integer([:positive])}"

  defp web_spec(servers, extra \\ %{}), do: Map.merge(%{"name" => "web", "role" => "web", "servers" => servers}, extra)

  defp update_project(project, attrs) do
    project
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
    |> Ash.update!()
  end

  defp placements(project) do
    Placement
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read!(authorize?: false)
  end

  test "a composition update on a materialization-enabled project writes the Placement rows" do
    project =
      Factory.create!(:project, %{
        slug: slug(),
        config: %{"placement_materialization" => true}
      })

    update_project(project, %{
      composition: [web_spec(["server4", "server5"], %{"memory_mb" => 4096})]
    })

    rows = placements(project)
    assert length(rows) == 2
    assert rows |> Enum.map(& &1.server_name) |> Enum.sort() == ["server4", "server5"]
    assert Enum.all?(rows, &(&1.name == "web" and &1.memory_mb == 4096 and &1.role == "web"))
  end

  test "a composition update WITHOUT materialization enabled writes nothing (staging contract)" do
    project = Factory.create!(:project, %{slug: slug()})

    update_project(project, %{composition: [web_spec(["server4"])]})

    assert placements(project) == []
  end

  test "flipping materialization on materializes the EXISTING composition" do
    project = Factory.create!(:project, %{slug: slug()})

    project =
      update_project(project, %{composition: [web_spec(["server6"], %{"cpu_units" => 6})]})

    assert placements(project) == []

    update_project(project, %{config: %{"placement_materialization" => "on"}})

    assert [row] = placements(project)
    assert row.server_name == "server6"
    assert row.cpu_units == 6
  end

  test "dropping a server from the composition removes its Placement row" do
    project =
      Factory.create!(:project, %{
        slug: slug(),
        config: %{"placement_materialization" => true}
      })

    project = update_project(project, %{composition: [web_spec(["server4", "server5"])]})
    assert length(placements(project)) == 2

    update_project(project, %{composition: [web_spec(["server5"])]})

    assert [row] = placements(project)
    assert row.server_name == "server5"
  end

  test "an unrelated update on a materialized project is a no-op" do
    project =
      Factory.create!(:project, %{
        slug: slug(),
        config: %{"placement_materialization" => true}
      })

    project = update_project(project, %{composition: [web_spec(["server4"])]})
    assert [_] = placements(project)

    update_project(project, %{domain: "renamed-#{project.slug}.test.com"})

    assert [row] = placements(project)
    assert row.server_name == "server4"
  end

  test "create with composition + materialization on materializes immediately" do
    project =
      Factory.create!(:project, %{
        slug: slug(),
        config: %{"placement_materialization" => true},
        composition: [web_spec(["server7"])]
      })

    assert [row] = placements(project)
    assert row.server_name == "server7"
  end
end
