defmodule OpsCenter.Domain.ProjectRepoChangeTest do
  @moduledoc "B-30: repo and branch are platform-admin fields, recorded on the timeline."
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Insight.ChangeEvent

  setup do
    project =
      Factory.create!(:project, %{
        slug: "b30-#{System.unique_integer([:positive])}",
        repo: "owner/old"
      })

    owner = Factory.create!(:user)

    ProjectMembership.add_member!(%{project_id: project.id, user_id: owner.id, role: :owner},
      authorize?: false
    )

    %{project: project, owner: owner, admin: Factory.create!(:admin)}
  end

  test "a project owner who is not a platform admin can't change repo or branch", %{
    project: p,
    owner: o
  } do
    assert {:error, %Forbidden{}} =
             Ash.update(p, %{repo: "owner/new"}, action: :update, actor: o)

    assert {:error, %Forbidden{}} =
             Ash.update(p, %{branch: "other"}, action: :update, actor: o)
  end

  test "a platform admin can, and the change is recorded by field name", %{project: p, admin: a} do
    assert {:ok, %{repo: "owner/new", branch: "next"}} =
             Ash.update(p, %{repo: "owner/new", branch: "next"}, action: :update, actor: a)

    assert [event] =
             ChangeEvent
             |> Ash.read!(authorize?: false)
             |> Enum.filter(&(&1.project_slug == p.slug))

    assert Enum.sort(event.subjects) == ["branch", "repo"]
    refute inspect(event) =~ "owner/new"
  end
end
