defmodule OpsCenter.Domain.FleetControlPinRoleTest do
  @moduledoc """
  B-892: pin ONE role, not the whole project.

  `repin_project` sets `ProjectIntent.desired_version` project-WIDE. For
  example_app that means freezing the customer-facing `web` role alongside the
  `compute` role you actually wanted to hold still — a blast radius nobody wants
  for "let this long parse finish".

  The per-placement `version_pinned` override already existed and the reconciler
  already honours it (`Placements.resolve/2` overlays it on the intent). What
  was missing was any way to SET it: `Placement`'s moduledoc says operators edit
  it "via the admin surface (a later increment)", and that increment never
  landed. This is it.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory

  setup do
    admin = Factory.create!(:admin)

    project =
      :project
      |> Factory.create!()
      |> Ash.Changeset.for_update(
        :update,
        %{
          composition: [
            %{"name" => "default", "role" => "web", "servers" => ["server4", "server5"]},
            %{"name" => "compute", "role" => "parse", "servers" => ["server6"]}
          ]
        },
        authorize?: false
      )
      |> Ash.update!()

    {:ok, admin: admin, project: project}
  end

  defp run(params, actor) do
    FleetControl
    |> Ash.ActionInput.for_action(:pin_role, params, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp composition(project_id) do
    Project |> Ash.get!(project_id, authorize?: false) |> Map.get(:composition)
  end

  defp entry(comp, name), do: Enum.find(comp, &(Map.get(&1, "name") == name))

  test "pins exactly one role and leaves the others alone", %{admin: admin, project: project} do
    # THE property. If this pinned `default` too, a deploy of a customer-facing
    # fix would stop reaching server4/5 — silently, since a pinned role is not
    # an error state.
    assert {:ok, msg} = run(%{project: project.slug, role: "compute", pinned: true}, admin)
    assert msg =~ "PINNED"

    comp = composition(project.id)
    assert entry(comp, "compute")["version_pinned"] == true
    refute entry(comp, "default")["version_pinned"] == true
  end

  test "unpinning is the same call with pinned: false", %{admin: admin, project: project} do
    {:ok, _} = run(%{project: project.slug, role: "compute", pinned: true}, admin)
    assert {:ok, msg} = run(%{project: project.slug, role: "compute", pinned: false}, admin)
    assert msg =~ "unpinned"

    assert project.id |> composition() |> entry("compute") |> Map.get("version_pinned") == false
  end

  test "an unknown role is REFUSED, not silently written", %{admin: admin, project: project} do
    # A typo'd name must not report success while the role keeps deploying —
    # the operator would believe their long job was protected and it would not
    # be. The error names the known entries so the typo is obvious.
    assert {:error, err} = run(%{project: project.slug, role: "comptue", pinned: true}, admin)
    msg = inspect(err)

    assert msg =~ "no composition entry"
    assert msg =~ "compute"

    # And nothing was written.
    comp = composition(project.id)
    refute entry(comp, "compute")["version_pinned"] == true
  end

  test "the other roles' fields survive the rewrite", %{admin: admin, project: project} do
    # The whole composition array is rewritten to change one entry, so the
    # untouched entries must come back byte-for-byte.
    before = project.id |> composition() |> entry("default")

    {:ok, _} = run(%{project: project.slug, role: "compute", pinned: true}, admin)

    assert project.id |> composition() |> entry("default") == before
  end

  test "an unknown project is refused", %{admin: admin} do
    assert {:error, _} = run(%{project: "no-such-project", role: "compute", pinned: true}, admin)
  end
end
