defmodule OpsCenter.Jobs.HeartbeatWatchdogTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.HeartbeatWatchdog

  describe "perform/1" do
    test "marks replicas with stale heartbeats as :down" do
      project = Factory.create!(:project, %{slug: "wdog-#{System.unique_integer([:positive])}"})
      server = Factory.create!(:server, %{name: "wdog-srv-#{System.unique_integer([:positive])}"})
      stale_at = DateTime.shift(DateTime.utc_now(), minute: -2)

      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: server.id,
          vm_name: "old-vm",
          health: :ok,
          last_heartbeat_at: stale_at
        },
        authorize?: false
      )
      |> Ash.create!()

      assert :ok = HeartbeatWatchdog.perform(%Oban.Job{})

      {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
      assert replica.health == :down
    end

    test "leaves fresh replicas alone" do
      project =
        Factory.create!(:project, %{slug: "wdog-fresh-#{System.unique_integer([:positive])}"})

      server =
        Factory.create!(:server, %{name: "wdog-fresh-srv-#{System.unique_integer([:positive])}"})

      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: server.id,
          vm_name: "fresh-vm",
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()

      assert :ok = HeartbeatWatchdog.perform(%Oban.Job{})

      {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
      assert replica.health == :ok
    end

    test "does not re-mark already-down replicas (idempotent)" do
      project =
        Factory.create!(:project, %{slug: "wdog-down-#{System.unique_integer([:positive])}"})

      server =
        Factory.create!(:server, %{name: "wdog-down-srv-#{System.unique_integer([:positive])}"})

      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: server.id,
          vm_name: "downed-vm",
          health: :down,
          last_heartbeat_at: DateTime.shift(DateTime.utc_now(), minute: -5)
        },
        authorize?: false
      )
      |> Ash.create!()

      assert :ok = HeartbeatWatchdog.perform(%Oban.Job{})
    end
  end
end
