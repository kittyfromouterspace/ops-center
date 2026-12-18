defmodule OpsCenter.Domain.DeploymentTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Deployment
  alias OpsCenter.Factory

  defp create_project(_) do
    project = Factory.create!(:project)
    %{project: project}
  end

  describe "create" do
    setup [:create_project]

    test "creates a deployment associated with a project", %{project: project} do
      deployment = Factory.create!(:deployment, %{project_id: project.id})

      assert deployment.id
      assert deployment.version
      assert deployment.status == :pending
      assert deployment.strategy == :rolling
      assert deployment.triggered_by == "test"
      assert deployment.project_id == project.id
    end

    test "creates a deployment with custom attributes", %{project: project} do
      now = DateTime.truncate(DateTime.utc_now(), :second)

      deployment =
        Factory.create!(:deployment, %{
          project_id: project.id,
          version: "20260310143000",
          status: :building,
          strategy: :blue_green,
          triggered_by: "github-webhook",
          started_at: now,
          metadata: %{"commit_sha" => "abc123"}
        })

      assert deployment.version == "20260310143000"
      assert deployment.status == :building
      assert deployment.strategy == :blue_green
      assert deployment.triggered_by == "github-webhook"
      assert deployment.started_at == now
      assert deployment.metadata == %{"commit_sha" => "abc123"}
    end

    test "enforces required version", %{project: project} do
      assert_raise Ash.Error.Invalid, fn ->
        Deployment
        |> Ash.Changeset.for_create(:create, %{project_id: project.id}, authorize?: false)
        |> Ash.create!()
      end
    end
  end

  describe "update" do
    setup [:create_project]

    test "transitions deployment status", %{project: project} do
      deployment = Factory.create!(:deployment, %{project_id: project.id})

      updated =
        deployment
        |> Ash.Changeset.for_update(:update, %{status: :deploying}, authorize?: false)
        |> Ash.update!()

      assert updated.status == :deploying

      completed =
        updated
        |> Ash.Changeset.for_update(
          :update,
          %{
            status: :completed,
            completed_at: DateTime.truncate(DateTime.utc_now(), :second),
            duration_seconds: 45
          },
          authorize?: false
        )
        |> Ash.update!()

      assert completed.status == :completed
      assert completed.duration_seconds == 45
    end

    test "records error information on failure", %{project: project} do
      deployment = Factory.create!(:deployment, %{project_id: project.id})

      failed =
        deployment
        |> Ash.Changeset.for_update(
          :update,
          %{status: :failed, error_message: "Build failed: exit code 1"},
          authorize?: false
        )
        |> Ash.update!()

      assert failed.status == :failed
      assert failed.error_message == "Build failed: exit code 1"
    end
  end

  describe "read" do
    setup [:create_project]

    test "lists all deployments", %{project: project} do
      Factory.create!(:deployment, %{project_id: project.id})
      Factory.create!(:deployment, %{project_id: project.id})

      deployments = Ash.read!(Deployment, authorize?: false)
      assert length(deployments) >= 2
    end

    test "reads a deployment by ID", %{project: project} do
      deployment = Factory.create!(:deployment, %{project_id: project.id})

      found = Ash.get!(Deployment, deployment.id, authorize?: false)
      assert found.id == deployment.id
      assert found.project_id == project.id
    end
  end

  describe "active action" do
    setup [:create_project]

    test "returns only active deployments", %{project: project} do
      Factory.create!(:deployment, %{project_id: project.id, status: :pending})
      Factory.create!(:deployment, %{project_id: project.id, status: :building})
      Factory.create!(:deployment, %{project_id: project.id, status: :completed})
      Factory.create!(:deployment, %{project_id: project.id, status: :failed})

      active = Deployment.active!(authorize?: false)

      statuses = Enum.map(active, & &1.status)
      assert :pending in statuses
      assert :building in statuses
      refute :completed in statuses
      refute :failed in statuses
    end
  end
end
