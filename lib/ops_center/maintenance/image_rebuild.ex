defmodule OpsCenter.Maintenance.ImageRebuild do
  @moduledoc """
  B-1599: rebuild a project's guest image from the commit it ALREADY runs — the
  remediation `GuestImageStale` names ("a REDEPLOY … rebuilding the same commit
  is enough"), as a bounded action an agent can propose and a human approves.

  Policy decision (2026-09-26): `:deploy` stays forbidden — shipping NEW code is
  not an agent action. This is narrower: it can only re-run the build of the
  deployed commit, so the one thing that changes is the image's userspace (a
  fresh Alpine base from the nightly prebake). It is **guarded**. Since
  2026-11-03 a proposal for a project with an open stale-image alert and live
  replicas on two servers is approved by policy (`OpsCenter.Agent.ImageRebuildAuto`);
  a single-homed project's rebuild still waits for a human, who picks the
  window. The fences below apply to both.

  The mechanism is the normal build path: `BuildIntake.enqueue_build/3` for the
  intent's current ref. Artifacts are content-addressed, so the new image is a
  new artifact; `PromoteIntentOnReadyArtifact` promotes it (its `source_ref`
  still matches the intent) and the reconciler swaps onto it.

  Refused, never guessed:

    * `:bare_metal` projects (fusebox) have no guest image;
    * a PINNED intent — the operator owns its cadence (a rebuild would not
      promote anyway, B-192);
    * a push already in flight (the intent's target ref differs from the
      deployed artifact's commit) — that deploy refreshes the image itself;
    * a build already queued/building for the project;
    * no open `guest_image_stale` alert for the project (2026-10-21). A rebuild
      only changes the image's userspace, so it is the answer to exactly one
      question. While auto-approved it was raised for a missing VM (10-18) and
      a DuckDB permissions fault (10-19), neither of which a same-commit rebuild
      can fix; the 10-18 product then sat boot_token_stuck for ~9 h.
  """

  alias OpsCenter.ControlPlane.BuildIntake
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent

  require Ash.Query

  @doc """
  Queue a rebuild of `slug`'s deployed commit. Returns `{:ok, outcome_text}`
  or `{:error, reason}`. `opts[:enqueue]` (`(project, sha, branch) -> :ok |
  :error`) is injectable for tests.
  """
  @spec rebuild(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def rebuild(slug, opts \\ []) when is_binary(slug) do
    enqueue = Keyword.get(opts, :enqueue, &BuildIntake.enqueue_build/3)
    stale? = Keyword.get(opts, :image_stale?, &image_stale?/1)

    with {:ok, project} <- project(slug),
         :ok <- not_bare_metal(project),
         {:ok, intent} <- intent(project),
         :ok <- not_pinned(intent),
         {:ok, artifact} <- deployed_artifact(project, intent),
         :ok <- no_push_in_flight(intent, artifact),
         :ok <- no_build_in_flight(project),
         :ok <- stale_image_alert(slug, stale?) do
      branch = intent.source_branch || project.branch || "main"
      sha = artifact.source_ref

      case enqueue.(project, sha, branch) do
        :ok ->
          {:ok,
           "rebuild of #{slug} @ #{short(sha)} queued (current image #{short(artifact.artifact_hash)}" <>
             "#{built(artifact)}); the reconciler swaps onto the new artifact once it is ready"}

        :error ->
          {:error, :enqueue_failed}
      end
    end
  end

  defp project(slug) do
    case Project.by_slug(slug, authorize?: false) do
      {:ok, %Project{} = p} -> {:ok, p}
      {:ok, [%Project{} = p | _]} -> {:ok, p}
      _ -> {:error, {:unknown_project, slug}}
    end
  end

  defp not_bare_metal(%{deploy_strategy: :bare_metal}), do: {:error, :bare_metal_has_no_guest_image}

  defp not_bare_metal(_), do: :ok

  defp stale_image_alert(slug, stale?) do
    if stale?.(slug), do: :ok, else: {:error, :no_guest_image_stale_alert}
  end

  @doc """
  Is there an open (active or acknowledged) `guest_image_stale` alert for `slug`?
  Its scope is `<server>/<slug>` or `<server>/<slug>/<placement>`.
  """
  @spec image_stale?(String.t()) :: boolean()
  def image_stale?(slug) do
    case Alert.open(authorize?: false) do
      {:ok, alerts} ->
        Enum.any?(
          alerts,
          &(&1.alert_type == :guest_image_stale and alert_for?(&1.service_name, slug))
        )

      _ ->
        false
    end
  end

  @doc false
  def alert_for?(service_name, slug) when is_binary(service_name) do
    match?([_server, ^slug | _], String.split(service_name, "/"))
  end

  def alert_for?(_, _), do: false

  defp intent(project) do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project.id)
    |> OpsCenter.Ash.SafeRead.read_one(authorize?: false)
    |> case do
      {:ok, %ProjectIntent{} = i} -> {:ok, i}
      _ -> {:error, :no_intent}
    end
  end

  defp not_pinned(%{version_pinned: true}), do: {:error, :version_pinned}
  defp not_pinned(_), do: :ok

  defp deployed_artifact(project, %{desired_version: hash}) when is_binary(hash) do
    case BuildArtifact.for_hash(project.id, hash, authorize?: false) do
      {:ok, %BuildArtifact{source_ref: ref} = a} when is_binary(ref) -> {:ok, a}
      # desired_version still holds the git-SHA placeholder: a build is pending.
      _ -> {:error, :no_ready_artifact_for_desired_version}
    end
  end

  defp deployed_artifact(_, _), do: {:error, :no_desired_version}

  defp no_push_in_flight(intent, artifact) do
    target = intent.desired_source_ref || intent.source_ref

    if is_nil(target) or target == artifact.source_ref,
      do: :ok,
      else: {:error, {:deploy_in_flight, short(target)}}
  end

  defp no_build_in_flight(project) do
    BuildQueue
    |> Ash.Query.filter(project_id == ^project.id and status in [:queued, :building])
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, []} -> :ok
      {:ok, [_ | _]} -> {:error, :build_in_flight}
      {:error, e} -> {:error, {:build_queue_unreadable, e}}
    end
  end

  defp built(%{build_finished_at: %DateTime{} = at}), do: ", built #{Date.to_iso8601(DateTime.to_date(at))}"

  defp built(_), do: ""

  defp short(s) when is_binary(s), do: String.slice(s, 0, 12)
  defp short(_), do: "?"
end
