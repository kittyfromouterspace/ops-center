defmodule OpsCenter.ControlPlane.SyncIntentTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.ControlPlane.ConfigHash
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory

  describe "Project.update auto-syncs intent" do
    test "updating a hashable attribute updates desired_config_hash" do
      project = seeded_project()
      hash_before = current_intent_hash(project.id)

      {:ok, _} =
        project
        |> Ash.Changeset.for_update(:update, %{port: project.port + 1}, authorize?: false)
        |> Ash.update()

      hash_after = current_intent_hash(project.id)
      refute hash_before == hash_after
    end

    test "updating a non-hashable attribute keeps desired_config_hash stable" do
      project = seeded_project()
      hash_before = current_intent_hash(project.id)

      {:ok, _} =
        project
        |> Ash.Changeset.for_update(:update, %{name: "Renamed"}, authorize?: false)
        |> Ash.update()

      hash_after = current_intent_hash(project.id)
      assert hash_before == hash_after
    end

    test "no-op when no intent row exists for the project" do
      project = Factory.create!(:project, %{slug: slug()})

      {:ok, _} =
        project
        |> Ash.Changeset.for_update(:update, %{port: 9999}, authorize?: false)
        |> Ash.update()

      assert intent_for(project.id) == nil
    end
  end

  describe "B-172 #2 — target_servers edits sync replica_servers" do
    test "adding a server to target_servers updates intent.replica_servers" do
      project = seeded_project()
      assert intent_for(project.id).replica_servers == ["server1", "server2"]

      {:ok, _} =
        project
        |> Ash.Changeset.for_update(
          :update,
          %{target_servers: ["server1", "server2", "server4"]},
          authorize?: false
        )
        |> Ash.update()

      assert intent_for(project.id).replica_servers == ["server1", "server2", "server4"]
    end

    test "removing a server from target_servers updates intent.replica_servers" do
      project = seeded_project()

      {:ok, _} =
        project
        |> Ash.Changeset.for_update(:update, %{target_servers: ["server2"]}, authorize?: false)
        |> Ash.update()

      assert intent_for(project.id).replica_servers == ["server2"]
    end

    test "an empty target_servers does NOT wipe replica_servers" do
      project = seeded_project()

      {:ok, _} =
        project
        |> Ash.Changeset.for_update(:update, %{target_servers: []}, authorize?: false)
        |> Ash.update()

      assert intent_for(project.id).replica_servers == ["server1", "server2"]
    end

    test "a target_servers edit also recomputes desired_config_hash (env surface changed)" do
      # target_servers feeds the rendered env (peer/cluster topology), so
      # ConfigHash includes it: existing replicas get an apply_config with
      # the new server set while the new server gets its cold-start
      # placement. Both flow from the same intent update.
      project = seeded_project()
      hash_before = current_intent_hash(project.id)

      {:ok, _} =
        project
        |> Ash.Changeset.for_update(
          :update,
          %{target_servers: ["server1", "server2", "server5"]},
          authorize?: false
        )
        |> Ash.update()

      refute current_intent_hash(project.id) == hash_before
    end
  end

  describe "Secret.set_secret auto-syncs every project that binds it" do
    test "rotation propagates to all bound projects" do
      project_a = seeded_project()
      project_b = seeded_project()

      bind_secret(project_a, "rot_svc", "ROT", "v1")
      bind_secret(project_b, "rot_svc", "ROT", nil)

      hash_a_before = current_intent_hash(project_a.id)
      hash_b_before = current_intent_hash(project_b.id)

      Process.sleep(2)
      :ok = Secret.set_secret("rot_svc", "ROT", "v2", "rotated", authorize?: false)

      assert current_intent_hash(project_a.id) != hash_a_before
      assert current_intent_hash(project_b.id) != hash_b_before
    end
  end

  describe "ContainerBinding lifecycle auto-syncs intent" do
    test "creating a binding updates the project's hash" do
      project = seeded_project()
      hash_before = current_intent_hash(project.id)

      :ok = Secret.set_secret("svc", "K", "v", "d", authorize?: false)

      ContainerBinding
      |> Ash.Changeset.for_create(
        :create,
        %{
          project_id: project.id,
          project_slug: project.slug,
          env_var_name: "K",
          secret_service: "svc",
          secret_key: "K",
          is_active: true
        },
        authorize?: false
      )
      |> Ash.create!()

      refute hash_before == current_intent_hash(project.id)
    end

    test "destroying a binding updates the project's hash" do
      project = seeded_project()
      binding = bind_secret(project, "svc2", "K2", "v")

      hash_before = current_intent_hash(project.id)
      Ash.destroy!(binding, authorize?: false)
      refute hash_before == current_intent_hash(project.id)
    end

    # B-074 regression: the operator LiveView creates bindings by
    # project_slug ONLY (no project_id). Before the fix this left the
    # belongs_to relationship null, so neither the recompute trigger nor
    # ConfigHash saw the binding and desired_config_hash never moved —
    # the boot-critical env var was silently never delivered by the loop.
    test "creating a binding by project_slug only (no project_id) still updates the hash" do
      project = seeded_project()
      hash_before = current_intent_hash(project.id)

      :ok = Secret.set_secret("slug_only_svc", "SOK", "v", "d", authorize?: false)

      binding =
        ContainerBinding
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_slug: project.slug,
            env_var_name: "SOK",
            secret_service: "slug_only_svc",
            secret_key: "SOK",
            is_active: true
          },
          authorize?: false
        )
        |> Ash.create!()

      # project_id is resolved from the slug at the source.
      assert binding.project_id == project.id
      refute hash_before == current_intent_hash(project.id)
    end
  end

  defp seeded_project do
    project =
      Factory.create!(:project, %{
        slug: slug(),
        target_servers: ["server1", "server2"]
      })

    {:ok, hash} = ConfigHash.compute(project)

    ProjectIntent
    |> Ash.Changeset.for_create(
      :upsert_for_project,
      %{
        project_id: project.id,
        desired_version: "v1",
        desired_config_hash: hash,
        replica_servers: project.target_servers || [],
        paused: false
      },
      authorize?: false
    )
    |> Ash.create!()

    project
  end

  defp bind_secret(project, service, key, value) do
    if value, do: :ok = Secret.set_secret(service, key, value, "test", authorize?: false)

    ContainerBinding
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project.id,
        project_slug: project.slug,
        env_var_name: key,
        secret_service: service,
        secret_key: key,
        is_active: true
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  defp current_intent_hash(project_id) do
    intent = intent_for(project_id)
    intent && intent.desired_config_hash
  end

  defp intent_for(project_id) do
    case ProjectIntent.for_project(project_id, authorize?: false, not_found_error?: false) do
      {:ok, intent} -> intent
      _ -> nil
    end
  end

  defp slug, do: "sync-#{System.unique_integer([:positive])}"
end
