defmodule OpsCenter.MissionControlGroupMembershipTest do
  @moduledoc "Assigning a user to a whole mission group (the grouping membership convenience)."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.MissionControl

  defp member?(project_id, user_id) do
    {:ok, members} = ProjectMembership.list_for_project(project_id, authorize?: false)
    Enum.any?(members, &(&1.user_id == user_id))
  end

  test "assigns a user to every mission in a family, skips ungrouped, and is idempotent" do
    n = System.unique_integer([:positive])
    fam = "fam#{n}"
    admin = Factory.create!(:admin)
    user = Factory.create!(:user)

    p1 = Factory.create!(:project, %{slug: "a#{n}", mission_group: fam})
    p2 = Factory.create!(:project, %{slug: "b#{n}", mission_group: fam})
    other = Factory.create!(:project, %{slug: "c#{n}"})

    assert %{added: 2, already: 0, total: 2} =
             MissionControl.assign_user_to_group(fam, user.id, :member, admin)

    assert member?(p1.id, user.id)
    assert member?(p2.id, user.id)
    refute member?(other.id, user.id)

    # Re-running adds nothing (idempotent).
    assert %{added: 0, already: 2, total: 2} =
             MissionControl.assign_user_to_group(fam, user.id, :member, admin)
  end
end
