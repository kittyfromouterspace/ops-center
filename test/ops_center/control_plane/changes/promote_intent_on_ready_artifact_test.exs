defmodule OpsCenter.ControlPlane.Changes.PromoteIntentOnReadyArtifactTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenter.Repo

  # Helper: create an intent with a desired_source_ref and no desired_version.
  defp create_intent(project, source_ref) do
    ProjectIntent
    |> Ash.Changeset.for_create(
      :upsert_for_project,
      %{project_id: project.id, desired_source_ref: source_ref},
      authorize?: false
    )
    |> Ash.create!()
  end

  # B-192: flip an intent to version_pinned via the operator (:update) path.
  defp pin_intent(intent) do
    intent
    |> Ash.Changeset.for_update(:update, %{version_pinned: true}, authorize?: false)
    |> Ash.update!()
  end

  # Helper: insert an artifact directly via raw SQL (bypasses Ash after_action,
  # so only the DB trigger fires). Tests that the trigger is independent of the
  # Elixir application stack.
  defp raw_insert_artifact(project_id, hash, source_ref, status) do
    {:ok, pid_bin} = Ecto.UUID.dump(project_id)

    Repo.query!(
      """
      INSERT INTO build_artifacts
        (id, project_id, artifact_hash, source_ref, status, inserted_at, updated_at)
      VALUES
        (gen_random_uuid(), $1, $2, $3, $4, NOW(), NOW())
      """,
      [pid_bin, hash, source_ref, to_string(status)]
    )
  end

  defp raw_update_status(project_id, hash, new_status) do
    {:ok, pid_bin} = Ecto.UUID.dump(project_id)

    Repo.query!(
      "UPDATE build_artifacts SET status = $1, updated_at = NOW() WHERE project_id = $2 AND artifact_hash = $3",
      [to_string(new_status), pid_bin, hash]
    )
  end

  # B-4874: platform projects (system: true) move only by repin or the
  # release channel's approved rollout.
  defp mark_system!(project) do
    Repo.query!("UPDATE projects SET system = true WHERE id = $1", [
      Ecto.UUID.dump!(project.id)
    ])

    project
  end

  defp reload_intent(project_id) do
    require Ash.Query

    ProjectIntent
    |> Ash.Query.filter(project_id == ^project_id)
    |> Ash.read_one!(authorize?: false)
  end

  describe "DB trigger: promote_intent_on_ready_artifact" do
    test "promotes desired_version when artifact transitions to :ready via raw SQL" do
      project = Factory.create!(:project, %{slug: "trig-#{System.unique_integer([:positive])}"})
      source_ref = "abc#{System.unique_integer([:positive])}"
      hash = String.duplicate("a", 64)

      create_intent(project, source_ref)

      # Insert artifact as :building (trigger should NOT fire yet)
      raw_insert_artifact(project.id, hash, source_ref, :building)
      intent = reload_intent(project.id)
      assert is_nil(intent.desired_version)

      # Transition to :ready — trigger fires, promotes intent
      raw_update_status(project.id, hash, :ready)
      intent = reload_intent(project.id)
      assert intent.desired_version == hash
    end

    test "does not promote if source_ref does not match intent's desired_source_ref" do
      project =
        Factory.create!(:project, %{slug: "trig-nomatch-#{System.unique_integer([:positive])}"})

      create_intent(project, "sha-wanted")

      hash = String.duplicate("b", 64)
      raw_insert_artifact(project.id, hash, "sha-different", :building)
      raw_update_status(project.id, hash, :ready)

      intent = reload_intent(project.id)
      assert is_nil(intent.desired_version)
    end

    test "is idempotent: second status update to :ready does not error" do
      project =
        Factory.create!(:project, %{slug: "trig-idem-#{System.unique_integer([:positive])}"})

      source_ref = "sha#{System.unique_integer([:positive])}"
      hash = String.duplicate("c", 64)

      create_intent(project, source_ref)
      raw_insert_artifact(project.id, hash, source_ref, :building)
      raw_update_status(project.id, hash, :ready)

      # A second UPDATE of status to :ready (no-op at DB level for the intent)
      raw_update_status(project.id, hash, :ready)
      intent = reload_intent(project.id)
      assert intent.desired_version == hash
    end

    test "does not clobber intent that has moved to a newer desired_source_ref" do
      project =
        Factory.create!(:project, %{slug: "trig-stale-#{System.unique_integer([:positive])}"})

      old_ref = "sha-old-#{System.unique_integer([:positive])}"
      new_ref = "sha-new-#{System.unique_integer([:positive])}"
      old_hash = String.duplicate("d", 64)

      # Webhook moved intent to new_ref before old artifact finished building
      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{project_id: project.id, desired_source_ref: new_ref},
        authorize?: false
      )
      |> Ash.create!()

      raw_insert_artifact(project.id, old_hash, old_ref, :building)
      raw_update_status(project.id, old_hash, :ready)

      reloaded = reload_intent(project.id)

      # The old artifact's source_ref doesn't match the intent's desired_source_ref
      # so the trigger does not promote.
      assert reloaded.desired_version != old_hash
    end

    test "B-192: does NOT promote a version_pinned intent (raw SQL trigger)" do
      project =
        Factory.create!(:project, %{slug: "trig-pinned-#{System.unique_integer([:positive])}"})

      source_ref = "sha-pin-#{System.unique_integer([:positive])}"
      hash = String.duplicate("9", 64)

      project |> create_intent(source_ref) |> pin_intent()

      raw_insert_artifact(project.id, hash, source_ref, :building)
      raw_update_status(project.id, hash, :ready)

      intent = reload_intent(project.id)
      # Pinned: the matching artifact is ready, but desired_version stays held.
      assert is_nil(intent.desired_version)
    end

    test "B-387: drain_when_idle auto-promotes even pinned + with a mismatched source_ref" do
      project =
        Factory.create!(:project, %{
          slug: "trig-drain-#{System.unique_integer([:positive])}",
          rollout_strategy: :drain_when_idle
        })

      hash = String.duplicate("1", 64)
      # Mirrored-dependent shape: pinned AND the intent targets a STALE ref (no
      # webhook), so both the pin-skip and the source_ref guard would normally
      # block. drain_when_idle must override both.
      project |> create_intent("sha-stale-ref") |> pin_intent()

      raw_insert_artifact(
        project.id,
        hash,
        "sha-mirror-#{System.unique_integer([:positive])}",
        :building
      )

      raw_update_status(project.id, hash, :ready)

      assert reload_intent(project.id).desired_version == hash
    end

    test "B-4874: a pinned drain_when_idle SYSTEM project is not auto-promoted" do
      project =
        :project
        |> Factory.create!(%{
          slug: "trig-sys-#{System.unique_integer([:positive])}",
          rollout_strategy: :drain_when_idle
        })
        |> mark_system!()

      hash = String.duplicate("3", 64)
      project |> create_intent("sha-sys") |> pin_intent()

      raw_insert_artifact(project.id, hash, "sha-sys", :building)
      raw_update_status(project.id, hash, :ready)

      assert is_nil(reload_intent(project.id).desired_version)
    end
  end

  describe "Ash after_action: PromoteIntentOnReadyArtifact" do
    test "promotes via Ash mark_status :ready" do
      project =
        Factory.create!(:project, %{slug: "ash-promo-#{System.unique_integer([:positive])}"})

      source_ref = "sha#{System.unique_integer([:positive])}"
      hash = String.duplicate("e", 64)

      create_intent(project, source_ref)

      artifact =
        BuildArtifact
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            artifact_hash: hash,
            source_ref: source_ref,
            status: :building
          },
          authorize?: false
        )
        |> Ash.create!()

      artifact
      |> Ash.Changeset.for_update(:mark_status, %{new_status: :ready}, authorize?: false)
      |> Ash.update!()

      intent = reload_intent(project.id)
      assert intent.desired_version == hash
    end

    test "skips if intent's desired_source_ref has moved on" do
      project =
        Factory.create!(:project, %{slug: "ash-skip-#{System.unique_integer([:positive])}"})

      old_ref = "sha-old-#{System.unique_integer([:positive])}"
      new_ref = "sha-new-#{System.unique_integer([:positive])}"
      hash = String.duplicate("f", 64)

      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{project_id: project.id, desired_source_ref: new_ref},
        authorize?: false
      )
      |> Ash.create!()

      artifact =
        BuildArtifact
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            artifact_hash: hash,
            source_ref: old_ref,
            status: :building
          },
          authorize?: false
        )
        |> Ash.create!()

      artifact
      |> Ash.Changeset.for_update(:mark_status, %{new_status: :ready}, authorize?: false)
      |> Ash.update!()

      intent = reload_intent(project.id)
      refute intent.desired_version == hash
    end

    test "B-192: does NOT promote a version_pinned intent (Ash after_action)" do
      project =
        Factory.create!(:project, %{slug: "ash-pinned-#{System.unique_integer([:positive])}"})

      source_ref = "sha-pin-#{System.unique_integer([:positive])}"
      hash = String.duplicate("8", 64)

      project |> create_intent(source_ref) |> pin_intent()

      artifact =
        BuildArtifact
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            artifact_hash: hash,
            source_ref: source_ref,
            status: :building
          },
          authorize?: false
        )
        |> Ash.create!()

      artifact
      |> Ash.Changeset.for_update(:mark_status, %{new_status: :ready}, authorize?: false)
      |> Ash.update!()

      intent = reload_intent(project.id)
      assert is_nil(intent.desired_version)
    end

    test "B-387: drain_when_idle auto-promotes even pinned + mismatched ref (Ash path)" do
      project =
        Factory.create!(:project, %{
          slug: "ash-drain-#{System.unique_integer([:positive])}",
          rollout_strategy: :drain_when_idle
        })

      hash = String.duplicate("2", 64)
      project |> create_intent("sha-stale") |> pin_intent()

      artifact =
        BuildArtifact
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            artifact_hash: hash,
            source_ref: "sha-mirror-#{System.unique_integer([:positive])}",
            status: :building
          },
          authorize?: false
        )
        |> Ash.create!()

      artifact
      |> Ash.Changeset.for_update(:mark_status, %{new_status: :ready}, authorize?: false)
      |> Ash.update!()

      assert reload_intent(project.id).desired_version == hash
    end

    test "B-4874: a pinned drain_when_idle SYSTEM project is not auto-promoted (Ash path)" do
      project =
        :project
        |> Factory.create!(%{
          slug: "ash-sys-#{System.unique_integer([:positive])}",
          rollout_strategy: :drain_when_idle
        })
        |> mark_system!()

      hash = String.duplicate("4", 64)
      project |> create_intent("sha-sys") |> pin_intent()

      BuildArtifact
      |> Ash.Changeset.for_create(
        :create,
        %{project_id: project.id, artifact_hash: hash, source_ref: "sha-sys", status: :building},
        authorize?: false
      )
      |> Ash.create!()
      |> Ash.Changeset.for_update(:mark_status, %{new_status: :ready}, authorize?: false)
      |> Ash.update!()

      assert is_nil(reload_intent(project.id).desired_version)
    end

    test "B-192: operator can still advance a pinned intent's desired_version directly" do
      project =
        Factory.create!(:project, %{slug: "ash-pin-adv-#{System.unique_integer([:positive])}"})

      hash = String.duplicate("7", 64)

      intent =
        project |> create_intent("sha-#{System.unique_integer([:positive])}") |> pin_intent()

      advanced =
        intent
        |> Ash.Changeset.for_update(:update, %{desired_version: hash}, authorize?: false)
        |> Ash.update!()

      assert advanced.desired_version == hash
      assert advanced.version_pinned == true
    end
  end
end
