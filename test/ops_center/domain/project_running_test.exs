defmodule OpsCenter.Domain.ProjectRunningTest do
  @moduledoc "B-673: `running?` / `live_replica_count` derive running-truth from replica_states, not the dead `status` field."
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory

  defp uniq(p), do: "#{p}-#{System.unique_integer([:positive])}"

  defp heartbeat!(project, server, health) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: project.id,
        server_id: server.id,
        health: health,
        last_heartbeat_at: DateTime.utc_now()
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  test "running? is true for a heartbeating project even though status stays :stopped" do
    # Mirrors the coding_agent / other_app case: default status, live VM.
    project = Factory.create!(:project, %{slug: uniq("run")})
    server = Factory.create!(:server, %{name: uniq("run-srv")})
    heartbeat!(project, server, :ok)

    {:ok, loaded} =
      Ash.get(Project, project.id, load: [:running?, :live_replica_count], authorize?: false)

    assert loaded.status == :stopped
    assert loaded.running? == true
    assert loaded.live_replica_count == 1
  end

  test "running? is false when the only replica is down" do
    project = Factory.create!(:project, %{slug: uniq("down")})
    server = Factory.create!(:server, %{name: uniq("down-srv")})
    heartbeat!(project, server, :down)

    {:ok, loaded} =
      Ash.get(Project, project.id, load: [:running?, :live_replica_count], authorize?: false)

    assert loaded.running? == false
    assert loaded.live_replica_count == 0
  end

  test "running? is false for a project with no replicas" do
    project = Factory.create!(:project, %{slug: uniq("none")})

    {:ok, loaded} = Ash.get(Project, project.id, load: [:running?], authorize?: false)
    assert loaded.running? == false
  end
end
