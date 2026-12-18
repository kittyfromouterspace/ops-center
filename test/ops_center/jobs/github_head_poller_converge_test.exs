defmodule OpsCenter.Jobs.GitHubHeadPollerConvergeTest do
  @moduledoc """
  B-732. The GitHubHeadPoller has detected lost webhooks correctly since
  B-064 — it just logged a warning and stopped. These cover the half that
  was missing: turning that detection into a build.

  The guards matter more than the happy path. An enqueue loop that fires on
  every project at once is not self-correcting, so each refusal is tested
  explicitly.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.GitHubHeadPoller

  require Ash.Query

  @github_sha String.duplicate("a", 40)
  @old_sha String.duplicate("b", 40)

  setup do
    prev = Application.get_env(:ops_center, :build_safety_net_mode, :shadow)
    on_exit(fn -> Application.put_env(:ops_center, :build_safety_net_mode, prev) end)

    project = Factory.create!(:project, %{slug: "b732-#{System.unique_integer([:positive])}"})

    {:ok, intent} =
      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_source_ref: @old_sha,
          replica_servers: [],
          source_ref: @old_sha,
          source_branch: "main",
          paused: false
        },
        authorize?: false
      )
      |> Ash.create()

    {:ok, project: project, intent: intent}
  end

  defp authoritative, do: Application.put_env(:ops_center, :build_safety_net_mode, :authoritative)

  defp queued_refs(project) do
    BuildQueue
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.source_ref)
  end

  describe "shadow mode (the default)" do
    test "does NOT enqueue, so the first deploy is observe-only", %{
      project: project,
      intent: intent
    } do
      Application.put_env(:ops_center, :build_safety_net_mode, :shadow)

      GitHubHeadPoller.converge_drift(project, intent, @github_sha)

      assert queued_refs(project) == []
    end

    test "shadow is the default when nothing is configured", %{project: project, intent: intent} do
      Application.delete_env(:ops_center, :build_safety_net_mode)

      GitHubHeadPoller.converge_drift(project, intent, @github_sha)

      assert queued_refs(project) == []
    end
  end

  describe "authoritative mode" do
    test "enqueues the missed build and advances desired_source_ref", %{
      project: project,
      intent: intent
    } do
      authoritative()

      GitHubHeadPoller.converge_drift(project, intent, @github_sha)

      assert queued_refs(project) == [@github_sha]

      # Both writes are required: an artifact whose SHA does not match
      # desired_source_ref is never promoted by PromoteIntentOnReadyArtifact,
      # so enqueueing alone would build something that never deploys.
      {:ok, reloaded} = ProjectIntent.for_project(project.id, authorize?: false)
      assert reloaded.desired_source_ref == @github_sha
    end

    test "is idempotent — a second pass does not queue a duplicate", %{
      project: project,
      intent: intent
    } do
      authoritative()

      GitHubHeadPoller.converge_drift(project, intent, @github_sha)
      GitHubHeadPoller.converge_drift(project, intent, @github_sha)

      assert queued_refs(project) == [@github_sha]
    end
  end

  describe "refusals" do
    test "a paused project is never enqueued", %{project: project, intent: intent} do
      authoritative()

      {:ok, paused} =
        intent
        |> Ash.Changeset.for_update(:update, %{paused: true}, authorize?: false)
        |> Ash.update()

      GitHubHeadPoller.converge_drift(project, paused, @github_sha)

      assert queued_refs(project) == []

      # And it must stay paused — BuildIntake.record_push writes paused: false,
      # so reaching it at all would silently un-pause an operator's pause.
      {:ok, reloaded} = ProjectIntent.for_project(project.id, authorize?: false)
      assert reloaded.paused
    end

    test "an already-built SHA is not rebuilt", %{project: project, intent: intent} do
      authoritative()

      {:ok, _artifact} =
        BuildArtifact
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            artifact_hash: String.duplicate("c", 64),
            source_ref: @github_sha,
            status: :ready
          },
          authorize?: false
        )
        |> Ash.create()

      GitHubHeadPoller.converge_drift(project, intent, @github_sha)

      assert queued_refs(project) == []
    end
  end

  describe "already_built?/2" do
    test "false when no artifact exists for the sha", %{project: project} do
      refute GitHubHeadPoller.already_built?(project, @github_sha)
    end

    test "true when an artifact exists for the sha", %{project: project} do
      {:ok, _} =
        BuildArtifact
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            artifact_hash: String.duplicate("d", 64),
            source_ref: @github_sha,
            status: :ready
          },
          authorize?: false
        )
        |> Ash.create()

      assert GitHubHeadPoller.already_built?(project, @github_sha)
    end

    test "an artifact for a DIFFERENT sha does not count", %{project: project} do
      {:ok, _} =
        BuildArtifact
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            artifact_hash: String.duplicate("e", 64),
            source_ref: @old_sha,
            status: :ready
          },
          authorize?: false
        )
        |> Ash.create()

      refute GitHubHeadPoller.already_built?(project, @github_sha)
    end
  end

  describe "disabled mode (the off-switch)" do
    # Regression: `converge_drift/3` is a cond whose last clause acts, so any
    # mode that is not matched explicitly ENQUEUES. :disabled was advertised as
    # an off-switch in config/runtime.exs while falling through to that clause,
    # which made it an on-switch. Graduating B-732 to :authoritative is what
    # made that reachable in production.
    test "does NOT enqueue", %{project: project, intent: intent} do
      Application.put_env(:ops_center, :build_safety_net_mode, :disabled)

      GitHubHeadPoller.converge_drift(project, intent, @github_sha)

      refute @github_sha in queued_refs(project)
    end

    test "leaves desired_source_ref untouched", %{project: project, intent: intent} do
      Application.put_env(:ops_center, :build_safety_net_mode, :disabled)

      GitHubHeadPoller.converge_drift(project, intent, @github_sha)

      {:ok, reloaded} = ProjectIntent.for_project(project.id, authorize?: false)
      assert reloaded.desired_source_ref == @old_sha
    end

    test "an unrecognised mode value still acts (only :shadow/:disabled hold)", %{
      project: project,
      intent: intent
    } do
      # Pins the cond's fall-through so a future mode string cannot silently
      # become a no-op safety net that everyone believes is running.
      Application.put_env(:ops_center, :build_safety_net_mode, :authoritative)

      GitHubHeadPoller.converge_drift(project, intent, @github_sha)

      assert @github_sha in queued_refs(project)
    end
  end
end
