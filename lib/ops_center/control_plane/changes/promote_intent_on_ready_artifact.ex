defmodule OpsCenter.ControlPlane.Changes.PromoteIntentOnReadyArtifact do
  @moduledoc """
  Ash `after_action` change for `BuildArtifact`. When an artifact's
  status transitions to `:ready` (and the artifact has a `source_ref`),
  find the matching `ProjectIntent` for the same project and update its
  `desired_version` from the git-SHA placeholder to the artifact's
  content hash.

  This is the bridge from the Phase 1 webhook (which stores `source_ref`
  as a placeholder) to the Phase 2 declarative model (which stores the
  artifact hash). Once the build pipeline reports `:ready`, the intent
  flips to the real hash and the reconciler can converge.

  Idempotent: if the intent's `desired_version` is already the artifact
  hash, no update is performed.
  """

  use Ash.Resource.Change

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent

  require Ash.Query
  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, artifact ->
      maybe_promote(artifact)
      {:ok, artifact}
    end)
  end

  defp maybe_promote(%{status: :ready, source_ref: ref, project_id: pid, artifact_hash: hash} = artifact)
       when is_binary(ref) and is_binary(hash) and is_binary(pid) do
    case fetch_intent(pid) do
      nil ->
        :no_intent

      intent ->
        cond do
          intent.desired_version == hash ->
            :already_promoted

          # B-5140: a project following `latest` is pinned (so the DB trigger
          # holds too); the build of the tag it targets waits for a person's
          # approval instead of going live.
          follows_latest?(intent.project_id) ->
            if intent_target_ref(intent) == ref,
              do: OpsCenter.ControlPlane.LatestTag.hold(intent, artifact),
              else: :stale_artifact

          # B-192: a pinned project rides artifacts on its own cadence — the
          # operator advances desired_version deliberately (via :update), so a
          # fresh build must NOT auto-promote it. We still log that a newer
          # artifact is available (the /drift "newer artifact available" signal).
          #
          # B-387 EXCEPTION: a `:drain_when_idle` rollout is the opposite intent —
          # the reconciler should auto-advance and the idle-gated `:swap_wait_idle`
          # gate makes it safe (the node finishes its in-flight downloads/index/
          # parse, THEN swaps; no work lost, no manual repin between runs). So a
          # pinned drain_when_idle project DOES auto-promote, like an unpinned one.
          # This branch sits BEFORE the `intent_target_ref` guard on purpose: a
          # reuse-dependent (example_app_ingest/build/parse) gets no webhook push, so
          # its intent ref is stale and that guard would reject every MIRRORED
          # artifact (B-193). Ordering is from serialized builds (newest mirror
          # wins); a drain-gated swap + the next push self-correct any anomaly.
          Map.get(intent, :version_pinned, false) ->
            if drain_when_idle?(intent.project_id) do
              promote(intent, hash)
            else
              Logger.info(
                "PromoteIntent: project=#{intent.project_id} PINNED — artifact #{String.slice(hash, 0, 12)} ready but desired_version held"
              )

              :pinned
            end

          intent_target_ref(intent) != ref ->
            # Intent has moved on to a newer push; don't clobber.
            Logger.debug(
              "PromoteIntent: skipping — intent target ref=#{inspect(intent_target_ref(intent))} != artifact.source_ref=#{ref}"
            )

            :stale_artifact

          true ->
            promote(intent, hash)
        end
    end
  end

  defp maybe_promote(_), do: :skip

  # The webhook now writes git SHA into `desired_source_ref`. Older rows
  # may still carry it in `source_ref` (which is also the column the
  # webhook initially populated). Prefer the new column; fall back.
  defp intent_target_ref(%{desired_source_ref: ref}) when is_binary(ref), do: ref
  defp intent_target_ref(%{source_ref: ref}), do: ref
  defp intent_target_ref(_), do: nil

  # B-387: true when the project's rollout strategy is `:drain_when_idle`, the
  # idle-gated rollout that makes auto-advancing a pinned project safe.
  # B-4874: never for a platform (system) project — its version moves only by
  # repin or the release channel's approved rollout (mirrors the DB trigger).
  defp drain_when_idle?(project_id) do
    case Ash.get(Project, project_id, authorize?: false) do
      {:ok, %{system: true}} -> false
      {:ok, %{rollout_strategy: :drain_when_idle}} -> true
      _ -> false
    end
  end

  defp follows_latest?(project_id) do
    case Ash.get(Project, project_id, authorize?: false) do
      {:ok, project} -> OpsCenter.ControlPlane.LatestTag.follows?(project)
      _ -> false
    end
  end

  defp fetch_intent(project_id) do
    query = Ash.Query.filter(ProjectIntent, project_id == ^project_id)

    case OpsCenter.Ash.SafeRead.read_one(query, authorize?: false) do
      {:ok, intent} -> intent
      _ -> nil
    end
  end

  defp promote(intent, hash) do
    # B-229 #4: stamp desired_version_set_at so the reconciler's deploy-coalesce
    # window can debounce rapid pushes. The DB trigger sets the same column in
    # the common path; this covers the rare case where the Ash change does the
    # write (trigger absent / not yet fired).
    case intent
         |> Ash.Changeset.for_update(
           :update,
           %{desired_version: hash, desired_version_set_at: DateTime.utc_now()},
           authorize?: false
         )
         |> Ash.update() do
      {:ok, _} ->
        Logger.info("PromoteIntent: project=#{intent.project_id} desired_version <- #{String.slice(hash, 0, 12)}")

        :promoted

      {:error, reason} ->
        Logger.warning("PromoteIntent: update failed: #{inspect(reason)}")
        :error
    end
  end
end
