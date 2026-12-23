defmodule OpsCenter.ControlPlane.Changes.MirrorArtifactToDependents do
  @moduledoc """
  B-193 (one-build-two-intents): when a `BuildArtifact` reaches `:ready`, mirror it
  to every project that declares this artifact's project slug as its
  `artifact_source_slug` — e.g. `example_app_ingest` reuses `example_app`'s artifacts
  instead of building its own (avoids a second Rust/MSRV build, B-191).

  The mirror is a sibling `BuildArtifact` row under the dependent project: same
  `artifact_hash`/`source_ref`/`artifact_kind`, `present_on_servers` copied from the
  source (the tarball IS present on those hosts — the fusebox side hardlinks the
  source slug's `artifacts/<src>/<hash>.tar.gz` under the dependent slug at apply
  time). It is created `:ready` so the dependent's reconciler can converge — but the
  dependent is typically `version_pinned` (B-192), so it does NOT auto-deploy; the
  operator advances `desired_version` deliberately.

  Idempotent (`for_hash` guard). No recursion: a dependent's slug has no further
  dependents in practice, and the guard stops a re-mirror.

  Pairs with `PromoteIntentOnReadyArtifact`: that promotes the source project's own
  intent; this fans the ready artifact out to reuse-dependents. Runs on both the
  `:create` (status `:ready`) and `:mark_status` (→ `:ready`) paths.
  """

  use Ash.Resource.Change

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Project

  require Ash.Query
  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, artifact ->
      if artifact.status == :ready, do: mirror(artifact)
      {:ok, artifact}
    end)
  end

  defp mirror(%{project_id: pid, artifact_hash: hash} = artifact) when is_binary(pid) and is_binary(hash) do
    with {:ok, %Project{} = source} <- fetch_project(pid),
         deps when deps != [] <- dependents(source.slug) do
      Enum.each(deps, fn dep -> mirror_to(dep, source, artifact) end)
    else
      _ -> :ok
    end
  rescue
    e -> Logger.warning("MirrorArtifact: crashed: #{inspect(e)}")
  end

  defp mirror(_), do: :ok

  defp fetch_project(id) do
    query = Ash.Query.filter(Project, id == ^id)
    SafeRead.read_one(query, authorize?: false)
  end

  defp dependents(source_slug) do
    query = Ash.Query.filter(Project, artifact_source_slug == ^source_slug)

    case SafeRead.read(query, authorize?: false) do
      {:ok, list} -> list
      _ -> []
    end
  end

  @doc """
  B-5262: mirror one artifact to one dependent now (promote to live picks a
  build test made before the pair was linked). Idempotent.
  """
  def mirror_to(dep, source, artifact) do
    case BuildArtifact.for_hash(dep.id, artifact.artifact_hash,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %BuildArtifact{}} ->
        :already_mirrored

      _ ->
        attrs = %{
          project_id: dep.id,
          artifact_hash: artifact.artifact_hash,
          artifact_kind: artifact.artifact_kind,
          source_ref: artifact.source_ref,
          source_branch: artifact.source_branch,
          size_bytes: artifact.size_bytes,
          present_on_servers: artifact.present_on_servers || [],
          # B-5263: live checks and refreshes with the rules of the build it runs.
          anonymise_rules: artifact.anonymise_rules,
          status: :ready
        }

        case BuildArtifact.create(attrs, authorize?: false) do
          {:ok, _} ->
            Logger.info(
              "MirrorArtifact: #{String.slice(artifact.artifact_hash, 0, 12)} #{source.slug} → #{dep.slug} (present_on=#{inspect(attrs.present_on_servers)})"
            )

          {:error, reason} ->
            Logger.warning("MirrorArtifact: mirror to #{dep.slug} failed: #{inspect(reason)}")
        end
    end
  end
end
