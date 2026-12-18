defmodule OpsCenter.Domain.ProjectTest do
  use OpsCenter.DataCase, async: true

  alias Ash.Error.Invalid
  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory

  describe "create" do
    test "creates a project with valid attributes" do
      project = Factory.create!(:project)

      assert project.id
      assert project.name =~ "Test Project"
      assert project.slug
      assert project.repo =~ "git@github.com"
      assert project.domain =~ ".test.com"
      assert project.database_name =~ "_db"
      assert project.status == :stopped
      assert project.deploy_strategy == :self_deploy
    end

    test "creates a project with custom attributes" do
      project =
        Factory.create!(:project, %{
          name: "Custom App",
          slug: "custom-app",
          repo: "git@github.com:org/custom-app.git",
          domain: "custom.example.com",
          database_name: "custom_db",
          status: :running,
          deploy_strategy: :blue_green,
          memory_mb: 1024,
          cpu_units: 2,
          port: 8080
        })

      assert project.name == "Custom App"
      assert project.slug == "custom-app"
      assert project.status == :running
      assert project.deploy_strategy == :blue_green
      assert project.memory_mb == 1024
      assert project.cpu_units == 2
      assert project.port == 8080
    end

    test "enforces required attributes" do
      assert_raise Invalid, fn ->
        Project
        |> Ash.Changeset.for_create(:create, %{name: "Missing fields"}, authorize?: false)
        |> Ash.create!()
      end
    end

    test "enforces unique slug" do
      Factory.create!(:project, %{slug: "unique-slug"})

      assert_raise Invalid, fn ->
        Factory.create!(:project, %{slug: "unique-slug"})
      end
    end

    test "sets default values" do
      project =
        Factory.create!(:project, %{
          name: "Defaults Test",
          slug: "defaults-test",
          repo: "git@github.com:test/defaults.git",
          domain: "defaults.test.com",
          database_name: "defaults_db"
        })

      assert project.branch == "main"
      assert project.memory_mb == 512
      assert project.cpu_units == 1
      assert project.health_path == "/health"
      assert project.status == :stopped
      assert project.config == %{}
      assert project.target_servers == ["server1"]
      assert project.playbook == "deploy-project.yml"
      assert project.deploy_strategy == :self_deploy
      assert project.port == 4000
      assert project.provisioned == false
    end
  end

  describe "read" do
    test "lists all projects" do
      Factory.create!(:project)
      Factory.create!(:project)

      projects = Ash.read!(Project, authorize?: false)
      assert length(projects) >= 2
    end

    test "reads a project by ID" do
      project = Factory.create!(:project)

      found = Ash.get!(Project, project.id, authorize?: false)
      assert found.id == project.id
      assert found.name == project.name
    end
  end

  describe "update" do
    test "updates project attributes" do
      project = Factory.create!(:project)

      updated =
        project
        |> Ash.Changeset.for_update(:update, %{status: :running, memory_mb: 2048}, authorize?: false)
        |> Ash.update!()

      assert updated.status == :running
      assert updated.memory_mb == 2048
    end
  end

  describe "destroy" do
    test "deletes a project" do
      project = Factory.create!(:project)

      Ash.destroy!(project, authorize?: false)

      assert {:error, _} = Ash.get(Project, project.id, authorize?: false)
    end
  end

  describe "cluster_bridge/1" do
    test "returns nil when no network_id" do
      assert Project.cluster_bridge(%{
               network_id: nil,
               slug: "anything",
               cluster_bridge_name: nil
             }) ==
               nil
    end

    test "returns explicit override when set" do
      assert Project.cluster_bridge(%{
               network_id: 1,
               slug: "ops_center",
               cluster_bridge_name: "br-custom"
             }) == "br-custom"
    end

    test "derives br-<slug-with-dashes> when override is nil" do
      assert Project.cluster_bridge(%{
               network_id: 1,
               slug: "ops_center",
               cluster_bridge_name: nil
             }) == "br-ops-center"

      assert Project.cluster_bridge(%{
               network_id: 4,
               slug: "example_app",
               cluster_bridge_name: nil
             }) == "br-example-app"
    end

    test "derives correctly when override is empty string" do
      assert Project.cluster_bridge(%{
               network_id: 1,
               slug: "ops_center",
               cluster_bridge_name: ""
             }) == "br-ops-center"
    end
  end
end
