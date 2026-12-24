defmodule OpsCenter.AnonymiseTest do
  @moduledoc """
  B-5263: coverage of a project = the rules of the build it runs, checked
  against the schema of its database. Every missing piece is said plainly.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Anonymise
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory

  @hash String.duplicate("a", 64)

  defp project!(attrs \\ %{}), do: Factory.create!(:project, Map.merge(%{stack: :laravel, database_name: "shop"}, attrs))

  defp runs!(project, rules) do
    BuildArtifact.create!(
      %{
        project_id: project.id,
        artifact_hash: @hash,
        artifact_kind: :tarball,
        status: :ready,
        anonymise_rules: rules
      },
      authorize?: false
    )

    ProjectIntent
    |> Ash.Changeset.for_create(:create, %{project_id: project.id, desired_version: @hash}, authorize?: false)
    |> Ash.create!()
  end

  defp schema(cols), do: fn _project -> {:ok, cols} end

  @cols [
    %{table: "users", column: "id", data_type: "bigint"},
    %{table: "users", column: "email", data_type: "varchar"}
  ]

  test "rules of the running build against the database schema" do
    p = project!()
    runs!(p, "version: 1\ntables:\n  users:\n    email: fake_email\n")

    assert {:ok, %{coverage: %{ok?: true}, version: @hash, digest: digest}} =
             Anonymise.coverage_for(p, schema: schema(@cols))

    assert is_binary(digest)
  end

  test "an uncovered column is reported" do
    p = project!()
    runs!(p, "version: 1\ntables: {}\n")

    assert {:ok, %{coverage: %{ok?: false, uncovered: [%{column: "email"}]}}} =
             Anonymise.coverage_for(p, schema: schema(@cols))
  end

  test "B-5302: a Postgres project is covered like a MySQL one" do
    p = project!(%{stack: :phoenix})
    runs!(p, "version: 1\ntables:\n  users:\n    email: fake_email\n")

    pg_cols = [
      %{table: "users", column: "id", data_type: "int8"},
      %{table: "users", column: "email", data_type: "varchar"}
    ]

    assert {:ok, %{coverage: %{ok?: true}}} = Anonymise.coverage_for(p, schema: schema(pg_cols))
  end

  test "each missing piece has its own answer" do
    assert {:error, :no_version, _} = Anonymise.coverage_for(project!(), schema: schema(@cols))

    p = project!()
    runs!(p, nil)
    assert {:error, :no_rules, msg} = Anonymise.coverage_for(p, schema: schema(@cols))
    assert msg =~ ".opscenter/anonymise.yml"

    p = project!()
    runs!(p, "version: 7\n")
    assert {:error, :invalid_rules, msg} = Anonymise.coverage_for(p, schema: schema(@cols))
    assert msg =~ "version"

    p = project!()
    runs!(p, "version: 1\ntables: {}\n")

    assert {:error, :schema, msg} =
             Anonymise.coverage_for(p, schema: fn _ -> {:error, :unreachable} end)

    assert msg =~ "schema"
  end
end
