defmodule OpsCenter.ControlPlane.BuildIntake do
  @moduledoc """
  The single path by which "this commit should be built" becomes a fact (B-732).

  Extracted from `GitHubWebhookController` so the webhook and the
  `GitHubHeadPoller` safety net cannot drift apart — B-732's acceptance
  requires the safety net enqueue through the *same* path the webhook uses,
  not a parallel implementation of it.

  Two writes, in this order:

    1. `ProjectIntent.desired_source_ref` — the desired-state fact.
    2. A `BuildQueue` row — idempotent on `(project_id, source_ref)` while
       queued/building, so a re-push (or the safety net racing a webhook that
       did land) is a no-op upsert rather than a duplicate build.

  Both are required. Enqueueing without updating the intent produces an
  artifact that `PromoteIntentOnReadyArtifact` will not promote, because it
  matches on `intent.desired_source_ref`.
  """

  alias OpsCenter.ControlPlane.SyncIntent
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.ProjectIntent

  require Logger

  @doc """
  Record a push: upsert the intent, then enqueue the build.

  Returns `:ok` or `:error`. Callers decide how to surface failure — the
  webhook returns 500 so GitHub records a failed delivery; the poller logs
  and retries on its next tick.
  """
  @spec record_push(map(), String.t(), String.t()) :: :ok | :error
  def record_push(project, sha, branch) do
    with :ok <- upsert_intent(project, sha, branch) do
      enqueue_build(project, sha, branch)
    end
  end

  @doc """
  Upsert the project's ProjectIntent with the new desired source ref.

  `desired_version` stays nil until a `BuildArtifact` reaching `:ready`
  promotes it. See docs/future-architecture.md §4.1.
  """
  @spec upsert_intent(map(), String.t(), String.t()) :: :ok | :error
  def upsert_intent(project, sha, branch) do
    attrs = %{
      project_id: project.id,
      desired_source_ref: sha,
      replica_servers: project.target_servers || [],
      source_ref: sha,
      source_branch: branch,
      paused: false
    }

    case ProjectIntent
         |> Ash.Changeset.for_create(:upsert_for_project, attrs, authorize?: false)
         |> Ash.create() do
      {:ok, _intent} ->
        # Re-sync config hash explicitly — on the create path, the after_action
        # that auto-syncs from project mutations didn't fire. Idempotent.
        SyncIntent.sync_for_project(project.id)
        :ok

      {:error, reason} ->
        Logger.warning(
          "control_plane.build_intake intent upsert failed project=#{project.slug} reason=#{inspect(reason)}"
        )

        :error
    end
  end

  @doc "Enqueue a BuildQueue row. Idempotent on (project, sha) while queued/building."
  @spec enqueue_build(map(), String.t(), String.t()) :: :ok | :error
  def enqueue_build(project, sha, branch) do
    attrs = %{project_id: project.id, source_ref: sha, source_branch: branch}

    case BuildQueue
         |> Ash.Changeset.for_create(:enqueue, attrs, authorize?: false)
         |> Ash.create() do
      {:ok, %{status: status}} when status in [:queued, :building] ->
        :ok

      {:ok, row} ->
        # B-784: `:enqueue` is an upsert with `upsert_fields []`, so a conflict
        # returns the EXISTING row unchanged. If that row is terminal, nothing
        # was enqueued — and returning `:ok` here is how a merged change sat
        # undeployable for ~2 h while GitHubHeadPoller logged "ENQUEUED missed
        # build" every 5 minutes. The partial identity (B-784) should make this
        # unreachable; this clause exists so that if it ever IS reached, the
        # caller learns the truth instead of a comforting `:ok`.
        Logger.error(
          "control_plane.build_intake BuildQueue.enqueue returned a TERMINAL row " <>
            "project=#{project.slug} sha=#{String.slice(sha, 0, 12)} status=#{inspect(row.status)} — " <>
            "nothing was enqueued. The unique_pending identity is matching terminal rows (B-784)."
        )

        :error

      {:error, reason} ->
        Logger.warning(
          "control_plane.build_intake BuildQueue.enqueue failed project=#{project.slug} reason=#{inspect(reason)}"
        )

        :error
    end
  end
end
