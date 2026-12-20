defmodule OpsCenter.Release.RegisterPlatformTest do
  use OpsCenter.DataCase, async: true

  import ExUnit.CaptureIO

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Release.Bootstrap

  require Ash.Query

  defp register(opts \\ [version: "v1.1.1"]) do
    {result, _io} = with_io(fn -> Bootstrap.register_platform(opts) end)
    result
  end

  defp intent(project) do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read_one!(authorize?: false)
  end

  defp join(project, user) do
    ProjectMembership
    |> Ash.Changeset.for_create(
      :create,
      %{project_id: project.id, user_id: user.id, role: :owner},
      authorize?: false
    )
    |> Ash.create!()
  end

  test "registers the three platform projects, paused and with nothing to run" do
    assert {:ok, projects} = register()
    assert Enum.map(projects, & &1.slug) == ["ops_center", "build_agent", "fusebox"]

    for project <- projects do
      assert project.system
      assert project.branch == "v1.1.1"
      assert project.target_servers == []

      assert %{paused: true, version_pinned: true, desired_version: nil, replica_servers: []} =
               intent(project)
    end
  end

  test "is idempotent and does not touch an operator's intent" do
    {:ok, [ops_center | _]} = register()

    ops_center
    |> intent()
    |> Ash.Changeset.for_update(:update, %{paused: false}, authorize?: false)
    |> Ash.update!()

    assert {:ok, [again | _]} = register(version: "v1.1.2")
    assert again.id == ops_center.id
    assert again.branch == "v1.1.1"
    refute intent(again).paused
  end

  test "an existing project is marked, and only repointed on request" do
    Factory.create!(:project, %{
      slug: "ops_center",
      repo: "git@example.org:old/ops_center.git",
      branch: "main"
    })

    assert {:ok, [project | _]} = register()
    assert project.system
    assert project.repo == "git@example.org:old/ops_center.git"

    assert {:ok, [project | _]} =
             register(
               version: "v1.1.1",
               repoint: true,
               repos: %{"ops_center" => "https://git.example.org/ours/ops-center.git"}
             )

    assert project.repo == "https://git.example.org/ours/ops-center.git"
    assert project.branch == "v1.1.1"
  end

  test "refuses anything but a release tag" do
    assert {:error, _} = register(version: "main")
    assert Project.list!(authorize?: false) == []
  end

  describe "protection" do
    setup do
      {:ok, [project | _]} = register()
      admin = Factory.create!(:user, %{platform_role: :admin})
      user = Factory.create!(:user, %{platform_role: :user})
      %{project: project, admin: admin, user: user}
    end

    test "nobody can delete one or change its identity", %{project: project, admin: admin} do
      assert {:error, _} = Ash.destroy(project, actor: admin)
      assert {:error, _} = Ash.destroy(project, authorize?: false)
      assert {:error, _} = Project.update(project, %{slug: "other"}, actor: admin)

      assert {:error, _} =
               Project.update(project, %{repo: "https://example.org/x.git"}, actor: admin)

      assert {:ok, %{memory_mb: 4096}} = Project.update(project, %{memory_mb: 4096}, actor: admin)
    end

    test "only admins see them, even with a membership", %{
      project: project,
      admin: admin,
      user: user
    } do
      join(project, user)
      tenant = Factory.create!(:project)
      join(tenant, user)

      assert Enum.map(Project.list!(actor: user), & &1.id) == [tenant.id]
      assert length(Project.list!(actor: admin)) == 4
      assert {:error, _} = Project.update(project, %{name: "Mine"}, actor: user)
    end

    test "only admins see their secret bindings", %{admin: admin, user: user, project: project} do
      join(project, user)

      ContainerBinding.create_binding!(
        %{
          project_slug: "ops_center",
          env_var_name: "X_KEY",
          secret_service: "x",
          secret_key: "key"
        },
        actor: admin
      )

      assert [%{project_id: id}] = ContainerBinding.list_all!(actor: admin)
      assert id == project.id
      assert ContainerBinding.list_all!(actor: user) == []
    end

    test "an ordinary project can still be deleted" do
      assert :ok = Ash.destroy(Factory.create!(:project), authorize?: false)
    end
  end
end
