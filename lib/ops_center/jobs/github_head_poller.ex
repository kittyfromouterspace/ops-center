defmodule OpsCenter.Jobs.GitHubHeadPoller do
  @moduledoc """
  B-064: polls GitHub branch heads every 5 minutes.

  Compares the latest commit SHA on each project's tracked branch against
  the project's `desired_source_ref` to detect missed webhooks or stuck
  pipelines. Upserts `ProjectGitState` and emits `GitHubDrift` findings.
  """

  use Oban.Worker, max_attempts: 1

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.BuildIntake
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectGitState
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Infrastructure.GitHubClient
  alias OpsCenter.Infrastructure.GitHubToken
  alias OpsCenter.ReleaseChannel.Versions

  require Ash.Query
  require Logger

  # Grace before a drift is treated as a lost webhook rather than a build
  # still in flight. B-064 chose 900s; kept, since a normal build+converge
  # completes well inside it.
  @drift_grace_s 900

  @impl true
  def perform(%Oban.Job{}) do
    # B-5293: the installation token or the stored OAuth token
    case GitHubToken.get() do
      {:ok, token} ->
        projects = load_projects()

        results =
          Enum.map(projects, fn project ->
            result = poll_project(token, project)
            Process.sleep(poll_pause_ms())
            result
          end)

        failed = Enum.count(results, &match?({:error, _}, &1))
        msg = "GitHubHeadPoller: checked #{length(projects)} project(s), #{failed} failed"
        if failed > 0, do: Logger.warning(msg), else: Logger.info(msg)

        # Every project refused: the token is dead, not one repo's access.
        if projects != [] and Enum.all?(results, &match?({:error, {401, _}}, &1)),
          do: GitHubToken.rejected(:head_poller, 401)

      _ ->
        Logger.warning("GitHubHeadPoller: no GitHub token available")
    end

    :ok
  end

  defp poll_pause_ms, do: Application.get_env(:ops_center, :github_head_poll_pause_ms, 1_000)

  defp load_projects do
    Project
    |> Ash.Query.filter(not is_nil(repo))
    |> Ash.Query.filter(not is_nil(branch))
    # B-5140: `latest` is not a branch; LatestTag follows those projects.
    |> Ash.Query.filter(branch != ^OpsCenter.ControlPlane.LatestTag.ref())
    |> SafeRead.read(authorize?: false)
    |> case do
      {:ok, list} -> Enum.reject(list, &release_pinned?/1)
      _ -> []
    end
  end

  # B-5301: the release channel pins a platform project by setting its
  # `branch` to the release tag (Rollout.ensure_pinned → :adopt_as_system).
  # A tag has no refs/heads entry, so polling it failed every run. The tag
  # form is the channel's own (Versions.parse/1); an app project on a branch
  # that merely looks like a version is still polled.
  @doc false
  def release_pinned?(%{system: true, branch: branch}), do: match?({:ok, _}, Versions.parse(branch))

  def release_pinned?(_), do: false

  defp poll_project(token, project) do
    # Normalise any SSH or HTTPS remote URL to bare "owner/repo".
    # Repos stored as per-deploy-key aliases (git@github-<slug>:<org>/<repo>.git)
    # share the same format but with a custom host alias — strip any git@<host>: prefix.
    owner_repo =
      project.repo
      |> String.replace(~r/^git@[^:]+:/, "")
      |> String.replace(~r|^https?://github\.com/|, "")
      |> String.replace_suffix(".git", "")

    case GitHubClient.get_branch_head(token, owner_repo, project.branch) do
      {:ok, sha} ->
        upsert_success(project.id, sha)

        check_drift(project, sha)
        :ok

      {:error, reason} = err ->
        upsert_error(project.id, reason)
        err
    end
  end

  defp upsert_success(project_id, sha) do
    ProjectGitState.upsert(
      %{
        project_id: project_id,
        github_sha: sha,
        checked_at: DateTime.utc_now()
      },
      authorize?: false
    )
  rescue
    _ -> :ok
  end

  defp upsert_error(project_id, reason) do
    ProjectGitState.upsert(
      %{
        project_id: project_id,
        error: inspect(reason),
        checked_at: DateTime.utc_now()
      },
      authorize?: false
    )
  rescue
    _ -> :ok
  end

  defp check_drift(project, github_sha) do
    case ProjectIntent.for_project(project.id, authorize?: false) do
      {:ok, intent} ->
        if intent.desired_source_ref && intent.desired_source_ref != github_sha do
          intent_age_s = DateTime.diff(DateTime.utc_now(), intent.updated_at)

          if intent_age_s > @drift_grace_s do
            Logger.warning(
              "GitHubDrift: project #{project.id} — github head #{String.slice(github_sha, 0, 12)} != desired_source_ref #{String.slice(intent.desired_source_ref, 0, 12)}"
            )

            converge_drift(project, intent, github_sha)
          end
        end

      _ ->
        :ok
    end
  end

  # B-732: a detected drift becomes a build, not just a log line.
  #
  # This detector has existed since B-064 and correctly spots the exact
  # failure that lost a merge on 2026-07-26 (webhook 504 → no build_queue
  # row → the commit never deployed). It only ever logged a warning, after a
  # 15-minute grace, into a stream nobody watches — so in practice the only
  # recovery was a human noticing. That is the detect-without-act gap B-627
  # is about.
  #
  # Enqueues through `BuildIntake`, the same path the webhook uses, so the
  # safety net cannot drift from the primary path. `BuildQueue.enqueue` is
  # idempotent on (project, source_ref) while queued/building, so racing a
  # webhook that *did* land is a no-op upsert rather than a duplicate build.
  @doc false
  def converge_drift(project, intent, github_sha) do
    cond do
      intent.paused ->
        Logger.info("GitHubDrift: #{project.slug} is paused — not enqueueing")

      already_built?(project, github_sha) ->
        # The artifact exists; the gap is downstream of the build, so
        # enqueueing again would rebuild for nothing.
        Logger.info(
          "GitHubDrift: #{project.slug} already has an artifact for #{String.slice(github_sha, 0, 12)} — not enqueueing"
        )

      mode() == :disabled ->
        # A real off-switch: BUILD_SAFETY_NET_MODE=disabled must NOT enqueue.
        # The `true ->` branch below acts, so :disabled has to be matched
        # explicitly or the off-switch would be an on-switch. Detection still
        # runs (ProjectGitState + the GitHubDrift warning); only the act stops.
        Logger.info("GitHubDrift[disabled]: not enqueueing #{project.slug} @ #{String.slice(github_sha, 0, 12)}")

      mode() == :shadow ->
        Logger.warning(
          "GitHubDrift[shadow]: WOULD enqueue #{project.slug} @ #{String.slice(github_sha, 0, 12)} " <>
            "(set config :ops_center, :build_safety_net_mode, :authoritative to act)"
        )

      true ->
        case BuildIntake.record_push(project, github_sha, project.branch || "main") do
          :ok ->
            Logger.warning(
              "GitHubDrift: ENQUEUED missed build #{project.slug} @ #{String.slice(github_sha, 0, 12)} (webhook was lost)"
            )

          :error ->
            Logger.error("GitHubDrift: failed to enqueue #{project.slug} @ #{github_sha}")
        end
    end
  end

  @doc false
  def already_built?(project, sha) do
    BuildArtifact
    |> Ash.Query.filter(project_id == ^project.id and source_ref == ^sha)
    |> Ash.Query.limit(1)
    |> SafeRead.read(authorize?: false)
    |> case do
      {:ok, [_ | _]} -> true
      # Fail CLOSED for enqueueing: if we cannot tell whether it was built,
      # do not enqueue. A missed build is recovered on the next 5-minute
      # tick; a spurious rebuild storm is not self-correcting.
      {:ok, []} -> false
      _ -> true
    end
  end

  # B-732: graduated to :authoritative 2026-08-30 (see config/runtime.exs for the
  # shadow evidence and why it is safe). Resolution order is runtime config, so
  # BUILD_SAFETY_NET_MODE=shadow|disabled still overrides per-deploy. The
  # compiled-in default stays :shadow so a config-less environment (tests, a
  # fresh dev checkout) never enqueues real builds.
  defp mode do
    Application.get_env(:ops_center, :build_safety_net_mode, :shadow)
  end
end
