defmodule OpsCenterWeb.MissionRenameTest do
  @moduledoc """
  B-67: the mission settings form has a name field for whoever can manage the
  project; it saves through FleetControl's rename_project.
  """
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory

  require Ash.Query

  setup do
    project =
      Factory.create!(:project, %{
        name: "Example App",
        slug: "example_app_#{System.unique_integer([:positive])}",
        domain: "example-app.example.com"
      })

    %{project: project}
  end

  defp open(conn, project) do
    {:ok, view, _} = live(conn, ~p"/missions/#{project.slug}?tab=settings")
    OpsCenterWeb.LiveAwait.await_tab(view, :settings_team)
    view
  end

  defp open_form(view), do: view |> element("button[phx-click=show_edit_config]") |> render_click()

  defp submit(view, project, extra) do
    view
    |> form(~s(form[phx-submit="update_config"]),
      config: Map.merge(%{"domain" => project.domain}, extra)
    )
    |> render_submit()
  end

  test "an admin sees the name field with the current name", %{conn: conn, project: p} do
    view = conn |> log_in_user(Factory.create!(:admin)) |> open(p)
    open_form(view)

    assert has_element?(view, ~s(#config-name[name="config[name]"][value="Example App"]))
  end

  test "saving a new name renames the project and audits it", %{conn: conn, project: p} do
    view = conn |> log_in_user(Factory.create!(:admin)) |> open(p)
    open_form(view)

    html = submit(view, p, %{"name" => "  Example App Renamed  "})
    assert html =~ "MISSION CONFIG UPDATED"

    assert Project.get!(p.id, authorize?: false).name == "Example App Renamed"

    assert [_row] =
             OperatorAction
             |> Ash.Query.filter(project_id == ^p.id and action_type == :project_renamed)
             |> Ash.read!(authorize?: false)
  end

  test "a refused name shows the error and keeps the old name", %{conn: conn, project: p} do
    view = conn |> log_in_user(Factory.create!(:admin)) |> open(p)
    open_form(view)

    html = submit(view, p, %{"name" => String.duplicate("x", Project.name_max_length() + 1)})
    assert html =~ "FAILED TO UPDATE CONFIG"
    assert html =~ "at most #{Project.name_max_length()}"
    assert Project.get!(p.id, authorize?: false).name == "Example App"
  end

  test "the project's owner can rename from the form", %{conn: conn, project: p} do
    owner = Factory.create!(:user)

    ProjectMembership.add_member!(%{project_id: p.id, user_id: owner.id, role: :owner},
      authorize?: false
    )

    view = conn |> log_in_user(owner) |> open(p)
    open_form(view)
    assert has_element?(view, "#config-name")

    submit(view, p, %{"name" => "Owner Renamed"})
    assert Project.get!(p.id, authorize?: false).name == "Owner Renamed"
  end

  test "a viewer member gets no name field", %{conn: conn, project: p} do
    viewer = Factory.create!(:user)

    ProjectMembership.add_member!(%{project_id: p.id, user_id: viewer.id, role: :viewer},
      authorize?: false
    )

    view = conn |> log_in_user(viewer) |> open(p)

    refute has_element?(view, "button[phx-click=show_edit_config]")
    refute has_element?(view, "#config-name")
  end
end
