defmodule OpsCenter.Domain.FleetControlRenameTest do
  @moduledoc """
  B-67: a platform admin or the project's owner changes a project's display
  name over MCP (`rename_project`). Only `name` moves: the config hash is not
  recomputed and nothing restarts or reconciles.
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory

  require Ash.Query

  # Not a real hash: a recompute (SyncIntent) would overwrite it.
  @sentinel_hash "sentinel-config-hash"

  setup do
    admin = Factory.create!(:admin)
    owner = Factory.create!(:user)
    stranger = Factory.create!(:user)

    project =
      Factory.create!(:project, %{
        name: "Example App",
        slug: "example_app",
        target_servers: ["server1"]
      })

    ProjectMembership.add_member!(%{project_id: project.id, user_id: owner.id, role: :owner},
      authorize?: false
    )

    intent =
      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_version: "v1",
          desired_config_hash: @sentinel_hash,
          replica_servers: ["server1"],
          paused: false
        },
        authorize?: false
      )
      |> Ash.create!()

    {:ok, admin: admin, owner: owner, stranger: stranger, project: project, intent: intent}
  end

  defp run(params, actor) do
    FleetControl
    |> Ash.ActionInput.for_action(:rename_project, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp reload(project), do: Ash.get!(Project, project.id, authorize?: false)

  defp intent_for(project) do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read_one!(authorize?: false)
  end

  defp audit_rows(project) do
    OperatorAction
    |> Ash.Query.filter(project_id == ^project.id and action_type == :project_renamed)
    |> Ash.read!(authorize?: false)
  end

  test "an admin renames: only the name changes, with a short confirmation", %{
    admin: admin,
    project: p
  } do
    assert {:ok, msg} = run(%{project: "example_app", name: "Example App Two"}, admin)
    assert is_binary(msg)
    assert msg =~ "example_app"
    assert msg =~ "Example App Two"

    after_rename = reload(p)
    assert after_rename.name == "Example App Two"

    skip = [
      :name,
      :updated_at,
      :inserted_at,
      :__meta__,
      :__metadata__,
      :aggregates,
      :calculations
    ]

    assert Map.drop(after_rename, skip) == Map.drop(p, skip)
  end

  test "the config hash is not recomputed and the intent is untouched", %{
    admin: admin,
    project: p,
    intent: intent
  } do
    assert {:ok, _} = run(%{project: "example_app", name: "Example App Two"}, admin)

    after_rename = intent_for(p)
    assert after_rename.desired_config_hash == @sentinel_hash
    assert after_rename.updated_at == intent.updated_at
    assert after_rename.desired_version == intent.desired_version
    assert after_rename.paused == intent.paused
  end

  test "the project's owner may rename it", %{owner: owner, project: p} do
    assert {:ok, _} = run(%{project: "example_app", name: "Owner Named"}, owner)
    assert reload(p).name == "Owner Named"
  end

  # Refused at the action for a real and a missing slug alike: no slug leak.
  test "a non-admin non-member is forbidden and the name stays", %{stranger: stranger, project: p} do
    for slug <- ["example_app", "no_such_app"] do
      assert {:error, error} = run(%{project: slug, name: "Hijacked"}, stranger)
      assert %Forbidden{} = Ash.Error.to_error_class(error)
    end

    assert reload(p).name == "Example App"
    assert audit_rows(p) == []
  end

  test "a member who is not the owner is forbidden and the name stays", %{
    stranger: viewer,
    project: p
  } do
    ProjectMembership.add_member!(%{project_id: p.id, user_id: viewer.id, role: :viewer},
      authorize?: false
    )

    assert {:error, error} = run(%{project: "example_app", name: "Hijacked"}, viewer)
    assert %Forbidden{} = Ash.Error.to_error_class(error)
    assert reload(p).name == "Example App"
    assert audit_rows(p) == []
  end

  test "leading and trailing blanks are trimmed", %{admin: admin, project: p} do
    assert {:ok, _} = run(%{project: "example_app", name: "  Trimmed Name \n"}, admin)
    assert reload(p).name == "Trimmed Name"
  end

  test "empty and blank-only names are refused", %{admin: admin, project: p} do
    for name <- ["", "   ", "\n\t"] do
      assert {:error, error} = run(%{project: "example_app", name: name}, admin)
      assert Exception.message(error) =~ "empty"
    end

    assert reload(p).name == "Example App"
  end

  test "a name over the maximum length is refused", %{admin: admin, project: p} do
    max = Project.name_max_length()
    too_long = String.duplicate("a", max + 1)

    assert {:error, error} = run(%{project: "example_app", name: too_long}, admin)
    assert Exception.message(error) =~ "#{max}"
    assert reload(p).name == "Example App"

    exact = String.duplicate("b", max)
    assert {:ok, _} = run(%{project: "example_app", name: exact}, admin)
    assert reload(p).name == exact
  end

  test "an unchanged name is reported and writes nothing", %{admin: admin, project: p} do
    assert {:ok, msg} = run(%{project: "example_app", name: "Example App"}, admin)
    assert msg =~ "unchanged"
    assert audit_rows(p) == []
  end

  test "an unknown project is an error", %{admin: admin} do
    assert {:error, error} = run(%{project: "nope", name: "Whatever"}, admin)
    assert Exception.message(error) =~ "nope"
  end

  test "a rename writes a typed audit row", %{admin: admin, project: p} do
    assert {:ok, _} = run(%{project: "example_app", name: "Example App Two"}, admin)

    assert [row] = audit_rows(p)
    assert row.outcome == :ok
    assert row.actor_id == admin.id
    assert row.reason =~ "Example App"
    assert row.reason =~ "Example App Two"
  end
end
