defmodule OpsCenter.ControlPlane.BuildIntakeRequeueTest do
  @moduledoc """
  B-784: a failed build must be re-enqueueable for the same SHA.

  ## The production failure this pins

  `unique_pending` was `[:project_id, :source_ref]` with no status predicate,
  while both the action description and the identity's own comment claimed
  "while in :queued/:building". So a TERMINAL row matched the identity, the
  `:enqueue` upsert found it, `upsert_fields []` changed nothing, and Ash
  returned `{:ok, row}` — which `BuildIntake` mapped to `:ok`.

  Consequence, observed 2026-07-29: once a build failed — or was reaped by
  `StaleBuildReaper`, whose entire job is to fail a stuck row so the queue can
  move — that commit could never be rebuilt. The reaper unblocked the queue and
  its own `failed` row then blocked the retry. `GitHubHeadPoller` called the
  same path and logged `"ENQUEUED missed build"` every 5 minutes having
  enqueued nothing. A merged, green change sat undeployable for ~2 hours with
  no error anywhere.

  Two mechanisms cancelled each other out and both reported success.
  """
  use OpsCenter.DataCase, async: false

  import OpsCenter.Factory

  alias OpsCenter.ControlPlane.BuildIntake
  alias OpsCenter.Domain.BuildQueue

  require Ash.Query

  @sha "7f2b0debe7a856d7d1f80ff89ab268f56da4be92"

  defp rows_for(project) do
    BuildQueue
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read!(authorize?: false)
  end

  defp pending_for(project) do
    project |> rows_for() |> Enum.filter(&(&1.status in [:queued, :building]))
  end

  setup do
    %{project: create!(:project, %{slug: "bq-#{System.unique_integer([:positive])}"})}
  end

  test "the exact production sequence: enqueue -> claim -> fail -> enqueue again", %{
    project: project
  } do
    assert :ok = BuildIntake.enqueue_build(project, @sha, "main")
    assert [row] = pending_for(project)

    {:ok, row} =
      row
      |> Ash.Changeset.for_update(:claim, %{worker_node: "build_agent_x@10.0.0.1"}, authorize?: false)
      |> Ash.update()

    {:ok, _} =
      row
      |> Ash.Changeset.for_update(:mark_failed, %{error_message: "builder VM recreated"}, authorize?: false)
      |> Ash.update()

    assert pending_for(project) == [], "precondition: nothing pending after the failure"

    # THE assertion. Before B-784 this returned :ok and created nothing.
    assert :ok = BuildIntake.enqueue_build(project, @sha, "main")

    assert [_fresh] = pending_for(project),
           "a failed build must be re-enqueueable for the same SHA — " <>
             "otherwise StaleBuildReaper's reap permanently blocks the retry"
  end

  test "a reaped build is re-enqueueable via the same path GitHubHeadPoller uses", %{
    project: project
  } do
    # record_push/3 is what BOTH the webhook and the drift poller call, so the
    # poller's "ENQUEUED missed build" log must be able to be true.
    assert :ok = BuildIntake.record_push(project, @sha, "main")
    [row] = pending_for(project)

    {:ok, _} =
      row
      |> Ash.Changeset.for_update(:mark_failed, %{error_message: "reaped: stale :building"}, authorize?: false)
      |> Ash.update()

    assert :ok = BuildIntake.record_push(project, @sha, "main")
    assert [_] = pending_for(project)
  end

  test "still idempotent while PENDING — the property the identity exists for", %{
    project: project
  } do
    assert :ok = BuildIntake.enqueue_build(project, @sha, "main")
    assert :ok = BuildIntake.enqueue_build(project, @sha, "main")
    assert :ok = BuildIntake.enqueue_build(project, @sha, "main")

    assert length(pending_for(project)) == 1,
           "re-enqueueing a still-queued SHA must remain a no-op upsert"
  end

  test "idempotent against a row that is BUILDING, not just queued", %{project: project} do
    assert :ok = BuildIntake.enqueue_build(project, @sha, "main")
    [row] = pending_for(project)

    {:ok, _} =
      row
      |> Ash.Changeset.for_update(:claim, %{worker_node: "build_agent_x@10.0.0.1"}, authorize?: false)
      |> Ash.update()

    assert :ok = BuildIntake.enqueue_build(project, @sha, "main")

    assert length(pending_for(project)) == 1,
           "a build already in flight must not gain a second pending row"
  end

  test "a done build does not block a rebuild of the same SHA", %{project: project} do
    # Less harmful than the failed case, but the same defect: `done` shared the
    # identity too, so an explicit rebuild was silently dropped.
    assert :ok = BuildIntake.enqueue_build(project, @sha, "main")
    [row] = pending_for(project)

    {:ok, _} =
      row
      |> Ash.Changeset.for_update(:mark_done, %{artifact_hash: String.duplicate("a", 64)}, authorize?: false)
      |> Ash.update()

    assert :ok = BuildIntake.enqueue_build(project, @sha, "main")
    assert [_] = pending_for(project)
  end
end
