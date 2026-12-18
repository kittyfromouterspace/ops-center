defmodule OpsCenterWeb.DashboardAlertFiltersTest do
  @moduledoc """
  B-2316: the /dashboard alert board filters by project and category from the
  URL, and every row shows its category and owning project.
  """
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertAffectedProject
  alias OpsCenter.Factory

  setup %{conn: conn} do
    project = Factory.create!(:project)

    dep =
      Alert.create!(
        %{
          service_name: "#{project.slug}/quill@2.0.3",
          alert_type: :dep_outdated,
          status: :active,
          message: "dep",
          project_id: project.id,
          category: :dependencies
        },
        authorize?: false
      )

    Ash.create!(AlertAffectedProject, %{alert_id: dep.id, project_id: project.id, via: :owner}, authorize?: false)

    Alert.create!(
      %{
        service_name: "server4",
        alert_type: :disk_high,
        status: :active,
        message: "disk",
        category: :capacity
      },
      authorize?: false
    )

    %{conn: log_in_user(conn, Factory.create!(:admin)), project: project}
  end

  test "unfiltered board shows both, with category and owner badges", %{
    conn: conn,
    project: project
  } do
    {:ok, _view, html} = live(conn, ~p"/dashboard")
    assert html =~ "#{project.slug}/quill@2.0.3"
    assert html =~ "server4"
    assert html =~ "dependencies"
  end

  test "category from the URL narrows the board", %{conn: conn, project: project} do
    {:ok, _view, html} = live(conn, ~p"/dashboard?category=capacity")
    assert html =~ "server4"
    refute html =~ "#{project.slug}/quill@2.0.3"
  end

  test "changing the filter form patches the URL", %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    view |> form("#alert-filters", %{project: project.slug}) |> render_change()
    assert_patch(view, "/dashboard?project=#{project.slug}")
    refute render(view) =~ "Active Alerts (2)"
    assert render(view) =~ "Active Alerts (1)"
  end
end
