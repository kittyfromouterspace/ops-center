defmodule OpsCenter.Domain.ProjectMissionGroupTest do
  @moduledoc "B-308: Project.mission_group column round-trips and is inert to the config hash."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.ConfigHash
  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory

  test "mission_group defaults to nil and round-trips via by_slug" do
    project = Factory.create!(:project, %{slug: "mg-#{System.unique_integer([:positive])}"})
    assert project.mission_group == nil

    {:ok, updated} =
      project
      |> Ash.Changeset.for_update(:update, %{mission_group: "example_app"}, authorize?: false)
      |> Ash.update()

    assert updated.mission_group == "example_app"

    assert {:ok, %{mission_group: "example_app"}} =
             Project.by_slug(project.slug, authorize?: false)
  end

  test "setting mission_group does NOT change the desired config hash" do
    project = Factory.create!(:project, %{slug: "mg-#{System.unique_integer([:positive])}"})
    before_hash = ConfigHash.compute(project)

    {:ok, updated} =
      project
      |> Ash.Changeset.for_update(:update, %{mission_group: "ops_center"}, authorize?: false)
      |> Ash.update()

    assert ConfigHash.compute(updated) == before_hash
  end
end
