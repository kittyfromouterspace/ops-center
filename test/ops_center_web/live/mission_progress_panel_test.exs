defmodule OpsCenterWeb.MissionProgressPanelTest do
  @moduledoc "B-3140: the mission workspace opens on the project progress dashboard."

  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory
  alias OpsCenter.Insight.Situation
  alias OpsCenter.Planning.BacklogItem

  defp project do
    Factory.create!(:project, %{
      slug: "progress-view-#{System.unique_integer([:positive])}",
      name: "Progress View"
    })
  end

  defp backlog_item(%Project{slug: slug}, number, attrs) do
    defaults = %{number: number, title: "Ticket #{number}", status: :open, project_slugs: [slug]}

    {:ok, item} = Factory.create_ticket(Map.merge(defaults, attrs), authorize?: false)
    item
  end

  defp situation(%Project{slug: slug}, title) do
    Situation
    |> Ash.Changeset.for_create(
      :create,
      %{
        key: "single:#{System.unique_integer([:positive])}",
        title: title,
        rule: "single",
        projects: [slug],
        band: "P1",
        score: 80,
        status: :open
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  test "the default mission tab is the progress dashboard, project-scoped", %{conn: conn} do
    project = project()
    admin = Factory.create!(:admin)
    n = System.unique_integer([:positive])

    backlog_item(project, "B-#{n}40", %{
      title: "Progress visible ticket",
      family: "epic-visible",
      impact: 5
    })

    _elsewhere =
      :project
      |> Factory.create!(%{slug: "progress-elsewhere-#{n}"})
      |> backlog_item("B-#{n}41", %{title: "Hidden other ticket"})

    situation(project, "Progress visible situation")

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/missions/#{project.slug}")
    html = OpsCenterWeb.LiveAwait.await_html(view, :overview)

    assert html =~ "Mission progress"
    assert html =~ "Families under way"
    assert html =~ "Open backlogs"
    assert html =~ "Recently closed"
    assert html =~ "Soaking · not in prod"
    assert html =~ "SOC insights"
    assert html =~ "Progress visible ticket"
    assert html =~ "epic-visible"
    assert html =~ "Progress visible situation"
    refute html =~ "Hidden other ticket"

    assert has_element?(view, "#open-backlogs")
    assert has_element?(view, "#mission-progress")
  end

  test "the old operational overview is preserved under the SNAPSHOT tab", %{conn: conn} do
    project = project()
    admin = Factory.create!(:admin)

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/missions/#{project.slug}")
    OpsCenterWeb.LiveAwait.await_tab(view, :mission_data)

    html = view |> element("button[phx-value-tab=snapshot]") |> render_click()

    assert html =~ "Mission Profile"
    assert html =~ "Desired State"
    refute html =~ "Mission progress"
  end

  test "the full-queue link target pre-filters the backlog to this project", %{conn: conn} do
    project = project()
    admin = Factory.create!(:admin)
    n = System.unique_integer([:positive])

    backlog_item(project, "B-#{n}60", %{title: "In this mission"})

    _elsewhere =
      :project
      |> Factory.create!(%{slug: "progress-outside-#{n}"})
      |> backlog_item("B-#{n}61", %{title: "Outside this mission"})

    {:ok, _view, html} =
      conn |> log_in_user(admin) |> live(~p"/backlog?project=#{project.slug}")

    assert html =~ "In this mission"
    refute html =~ "Outside this mission"
  end

  test "refresh_progress re-reads the dashboard", %{conn: conn} do
    project = project()
    admin = Factory.create!(:admin)
    n = System.unique_integer([:positive])

    backlog_item(project, "B-#{n}50", %{title: "Before refresh"})

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/missions/#{project.slug}")
    OpsCenterWeb.LiveAwait.await_tab(view, :overview)

    assert has_element?(view, "#mission-progress")

    backlog_item(project, "B-#{n}51", %{title: "After refresh"})

    view |> element("button[phx-click=refresh_progress]") |> render_click()
    # B-3314: the refresh runs in the background.
    html = OpsCenterWeb.LiveAwait.await_html(view, :overview)
    assert html =~ "After refresh"
  end
end
