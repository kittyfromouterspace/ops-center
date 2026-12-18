defmodule OpsCenter.Domain.BuildQueueTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Factory

  describe "enqueue/1" do
    test "creates a :queued row" do
      project = Factory.create!(:project, %{slug: "bq-#{int()}"})

      {:ok, row} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{project_id: project.id, source_ref: "sha-1", source_branch: "main"},
          authorize?: false
        )
        |> Ash.create()

      assert row.status == :queued
      assert row.source_ref == "sha-1"
    end

    test "is idempotent on (project_id, source_ref): re-enqueue returns the same row" do
      project = Factory.create!(:project, %{slug: "bq-idem-#{int()}"})

      {:ok, first} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{project_id: project.id, source_ref: "sha-x", source_branch: "main"},
          authorize?: false
        )
        |> Ash.create()

      {:ok, second} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{project_id: project.id, source_ref: "sha-x", source_branch: "main"},
          authorize?: false
        )
        |> Ash.create()

      assert first.id == second.id
    end
  end

  describe "next_queued + claim + lifecycle" do
    test "next_queued returns oldest queued; claim flips to :building" do
      project = Factory.create!(:project, %{slug: "bq-life-#{int()}"})

      {:ok, _} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{project_id: project.id, source_ref: "sha-A"},
          authorize?: false
        )
        |> Ash.create()

      {:ok, next} = BuildQueue.next_queued(project.id, authorize?: false)
      assert next.source_ref == "sha-A"

      {:ok, claimed} =
        next
        |> Ash.Changeset.for_update(:claim, %{worker_node: "build@host"}, authorize?: false)
        |> Ash.update()

      assert claimed.status == :building
      assert claimed.claimed_by == "build@host"
      assert claimed.claimed_at
    end

    test "mark_done writes artifact_hash + finished_at" do
      project = Factory.create!(:project, %{slug: "bq-done-#{int()}"})

      {:ok, row} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{project_id: project.id, source_ref: "sha-done"},
          authorize?: false
        )
        |> Ash.create()

      {:ok, done} =
        row
        |> Ash.Changeset.for_update(:mark_done, %{artifact_hash: "ART"}, authorize?: false)
        |> Ash.update()

      assert done.status == :done
      assert done.artifact_hash == "ART"
      assert done.finished_at
    end

    test "mark_failed records error" do
      project = Factory.create!(:project, %{slug: "bq-fail-#{int()}"})

      {:ok, row} =
        BuildQueue
        |> Ash.Changeset.for_create(
          :enqueue,
          %{project_id: project.id, source_ref: "sha-fail"},
          authorize?: false
        )
        |> Ash.create()

      {:ok, failed} =
        row
        |> Ash.Changeset.for_update(:mark_failed, %{error_message: "boom"}, authorize?: false)
        |> Ash.update()

      assert failed.status == :failed
      assert failed.error_message == "boom"
    end
  end

  defp int, do: System.unique_integer([:positive])
end
