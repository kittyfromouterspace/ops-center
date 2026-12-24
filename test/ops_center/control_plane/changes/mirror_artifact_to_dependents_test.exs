defmodule OpsCenter.ControlPlane.Changes.MirrorArtifactToDependentsTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Factory

  require Ash.Query

  defp uniq(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  # A source project + a dependent that reuses its artifacts (B-193).
  defp source_and_dependent do
    source = Factory.create!(:project, %{slug: uniq("src")})

    dependent =
      :project
      |> Factory.create!(%{slug: uniq("dep")})
      |> Ash.Changeset.for_update(:update, %{artifact_source_slug: source.slug}, authorize?: false)
      |> Ash.update!()

    {source, dependent}
  end

  defp mirrored(dep_id, hash) do
    BuildArtifact.for_hash(dep_id, hash, authorize?: false, not_found_error?: false)
  end

  test "a :ready artifact is mirrored to a dependent (hash, kind, present_on copied)" do
    {source, dep} = source_and_dependent()
    hash = String.duplicate("a", 64)

    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: source.id,
        artifact_hash: hash,
        artifact_kind: :tarball,
        source_ref: "sha-#{uniq("r")}",
        present_on_servers: ["server4", "server5"],
        status: :ready
      },
      authorize?: false
    )
    |> Ash.create!()

    assert {:ok, %BuildArtifact{} = m} = mirrored(dep.id, hash)
    assert m.status == :ready
    assert m.artifact_kind == :tarball
    assert m.present_on_servers == ["server4", "server5"]
  end

  test "B-5263: the anonymisation rules travel with the mirror" do
    {source, dep} = source_and_dependent()
    hash = String.duplicate("e", 64)
    rules = "version: 1\ntables:\n  sessions: truncate_table\n"

    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: source.id,
        artifact_hash: hash,
        artifact_kind: :tarball,
        anonymise_rules: rules,
        status: :ready
      },
      authorize?: false
    )
    |> Ash.create!()

    assert {:ok, %BuildArtifact{anonymise_rules: ^rules}} = mirrored(dep.id, hash)
  end

  test "mirrors on the :mark_status → :ready transition too" do
    {source, dep} = source_and_dependent()
    hash = String.duplicate("b", 64)

    artifact =
      BuildArtifact
      |> Ash.Changeset.for_create(
        :create,
        %{project_id: source.id, artifact_hash: hash, artifact_kind: :tarball, status: :building},
        authorize?: false
      )
      |> Ash.create!()

    # Not ready yet → no mirror (for_hash with not_found_error?: false → {:ok, nil}).
    assert {:ok, nil} = mirrored(dep.id, hash)

    artifact
    |> Ash.Changeset.for_update(:mark_status, %{new_status: :ready}, authorize?: false)
    |> Ash.update!()

    assert {:ok, %BuildArtifact{}} = mirrored(dep.id, hash)
  end

  test "is idempotent — re-firing the :ready change does not duplicate the mirror" do
    {source, dep} = source_and_dependent()
    hash = String.duplicate("c", 64)

    artifact =
      BuildArtifact
      |> Ash.Changeset.for_create(
        :create,
        %{project_id: source.id, artifact_hash: hash, artifact_kind: :tarball, status: :building},
        authorize?: false
      )
      |> Ash.create!()

    # Re-fire the :ready transition twice on the SAME source row (the change runs
    # both times; the mirror's for_hash guard must prevent a duplicate).
    {:ok, a1} =
      artifact
      |> Ash.Changeset.for_update(:mark_status, %{new_status: :ready}, authorize?: false)
      |> Ash.update()

    {:ok, _a2} =
      a1
      |> Ash.Changeset.for_update(:mark_status, %{new_status: :ready}, authorize?: false)
      |> Ash.update()

    mirrors =
      BuildArtifact
      |> Ash.Query.filter(project_id == ^dep.id and artifact_hash == ^hash)
      |> Ash.read!(authorize?: false)

    assert length(mirrors) == 1
  end

  test "no dependents → no mirror (a plain project's artifact stays single)" do
    project = Factory.create!(:project, %{slug: uniq("solo")})
    hash = String.duplicate("d", 64)

    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{project_id: project.id, artifact_hash: hash, artifact_kind: :tarball, status: :ready},
      authorize?: false
    )
    |> Ash.create!()

    all =
      BuildArtifact
      |> Ash.Query.filter(artifact_hash == ^hash)
      |> Ash.read!(authorize?: false)

    assert length(all) == 1
  end
end
