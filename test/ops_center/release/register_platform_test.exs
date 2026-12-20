defmodule OpsCenter.Release.RegisterPlatformTest do
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureIO

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.FirecrackerManager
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
    {:ok, [_, builder, _]} = register()

    builder
    |> intent()
    |> Ash.Changeset.for_update(:update, %{paused: false}, authorize?: false)
    |> Ash.update!()

    assert {:ok, [_, again, _]} = register(version: "v1.1.2")
    assert again.id == builder.id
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

  test "OpsCenter cannot be resumed before its own settings are bound" do
    {:ok, [ops_center, _, host_agent]} = register()

    assert {:error, error} = ProjectIntent.resume(ops_center.id, authorize?: false)
    assert Exception.message(error) =~ "DATABASE_URL"
    assert intent(ops_center).paused

    assert {:ok, _} = ProjectIntent.resume(host_agent.id, authorize?: false)
    refute intent(host_agent).paused
  end

  describe "adopt_builder/1" do
    @hash String.duplicate("a", 64)
    @ref String.duplicate("b", 40)

    setup do
      previous = Application.get_env(:ops_center, FirecrackerManager, [])

      Application.put_env(
        :ops_center,
        FirecrackerManager,
        Keyword.put(previous, :fusebox_cookie, "test-cookie")
      )

      on_exit(fn -> Application.put_env(:ops_center, FirecrackerManager, previous) end)
      :ok
    end

    defp adopt(opts \\ []) do
      opts = Keyword.merge([server: "server1", artifact_hash: @hash, source_ref: @ref], opts)
      {result, _io} = with_io(fn -> Bootstrap.adopt_builder(opts) end)
      result
    end

    defp register_server(name) do
      with_io(fn -> {:ok, _} = Bootstrap.register_server(name, ip_address: "192.0.2.10") end)
    end

    test "records the release, wires the cookie through the sealed bundle and unpauses" do
      register_server("server1")
      {:ok, _} = register()

      assert {:ok, project} = adopt()
      assert project.target_servers == ["server1"]
      assert project.config["BUILD_WORKER"] == "enabled"
      refute inspect(project.config) =~ "test-cookie"

      assert %{
               paused: false,
               desired_version: @hash,
               desired_source_ref: @ref,
               replica_servers: ["server1"]
             } =
               intent(project)

      assert [%{env_var_name: "RELEASE_COOKIE", via: :bundle}] =
               ContainerBinding.list_all!(authorize?: false)

      assert [%{artifact_kind: :tarball, status: :ready, present_on_servers: ["server1"]}] =
               Ash.read!(BuildArtifact, authorize?: false)

      # Safe to repeat, but never replaces a running builder.
      assert {:ok, _} = adopt()
      assert {:error, _} = adopt(artifact_hash: String.duplicate("c", 64))
      assert intent(project).desired_version == @hash

      # Unless the operator says so, for a builder that can't build itself.
      other = String.duplicate("c", 64)
      assert {:ok, _} = adopt(artifact_hash: other, replace: true)
      assert intent(project).desired_version == other
    end

    test "leaves the builder paused when something is missing" do
      assert {:error, _} = adopt()
      {:ok, [_, builder, _]} = register()
      assert {:error, "server server1 is not registered"} = adopt()
      register_server("server1")
      assert {:error, _} = adopt(source_ref: "v1.1.1")
      assert intent(builder).paused
    end
  end

  describe "adopt_host_agent/1" do
    @agent_hash String.duplicate("d", 64)
    @agent_ref String.duplicate("e", 40)

    defp adopt_agent(opts \\ []) do
      opts = Keyword.merge([servers: ["server1", "server2"], artifact_hash: @agent_hash], opts)
      {result, _io} = with_io(fn -> Bootstrap.adopt_host_agent(opts) end)
      result
    end

    defp built_agent(project, hash, status \\ :ready) do
      BuildArtifact
      |> Ash.Changeset.for_create(
        :create,
        %{
          project_id: project.id,
          artifact_hash: hash,
          artifact_kind: :tarball,
          source_ref: @agent_ref,
          source_branch: project.branch,
          present_on_servers: ["server1"],
          status: status
        },
        authorize?: false
      )
      |> Ash.create!()
    end

    setup do
      register_server("server1")
      register_server("server2")
      {:ok, [_, _, host_agent]} = register()
      %{host_agent: host_agent}
    end

    test "hands the host agents to the reconciler at a release the pipeline built", %{
      host_agent: host_agent
    } do
      built_agent(host_agent, @agent_hash)

      assert {:ok, project} = adopt_agent()
      assert project.target_servers == ["server1", "server2"]

      assert %{
               paused: false,
               desired_version: @agent_hash,
               desired_source_ref: @agent_ref,
               source_ref: @agent_ref,
               replica_servers: ["server1", "server2"]
             } = intent(host_agent)

      # Safe to repeat; a different version goes through the pipeline instead.
      assert {:ok, _} = adopt_agent()
      assert {:error, _} = adopt_agent(artifact_hash: String.duplicate("f", 64))
      assert intent(host_agent).desired_version == @agent_hash
    end

    test "stays paused without a ready pipeline build or a known server", %{
      host_agent: host_agent
    } do
      assert {:error, "no ready fusebox build " <> _} = adopt_agent()

      built_agent(host_agent, @agent_hash, :building)
      assert {:error, "no ready fusebox build " <> _} = adopt_agent()

      assert {:error, "server server9 is not registered"} =
               adopt_agent(servers: ["server1", "server9"])

      assert {:error, _} = adopt_agent(servers: [])
      assert intent(host_agent).paused
    end
  end
end
