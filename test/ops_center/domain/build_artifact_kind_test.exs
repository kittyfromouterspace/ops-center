defmodule OpsCenter.Domain.BuildArtifactKindTest do
  @moduledoc "B-120: BuildArtifact.artifact_kind (:image default, :tarball opt-in)."
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Factory

  defp create_artifact(project, attrs) do
    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{project_id: project.id, artifact_hash: "h#{System.unique_integer([:positive])}"},
        attrs
      ),
      authorize?: false
    )
    |> Ash.create()
  end

  test "defaults to :image when unspecified (legacy/back-compat)" do
    project = Factory.create!(:project, %{slug: "bak-#{System.unique_integer([:positive])}"})
    assert {:ok, artifact} = create_artifact(project, %{})
    assert artifact.artifact_kind == :image
  end

  test "accepts :tarball" do
    project = Factory.create!(:project, %{slug: "bak-#{System.unique_integer([:positive])}"})
    assert {:ok, artifact} = create_artifact(project, %{artifact_kind: :tarball})
    assert artifact.artifact_kind == :tarball
  end

  test "rejects an unknown kind (one_of constraint)" do
    project = Factory.create!(:project, %{slug: "bak-#{System.unique_integer([:positive])}"})
    assert {:error, _} = create_artifact(project, %{artifact_kind: :bogus})
  end
end
