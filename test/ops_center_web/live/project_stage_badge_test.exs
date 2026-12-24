defmodule OpsCenterWeb.ProjectStageBadgeTest do
  @moduledoc """
  B-26 part B: Ops Center shows each project's stage next to its name. A
  project nobody marked is a test site (OPS_CENTER_STAGE=test, noindex), so
  the UI says so instead of showing nothing.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenter.Projects.Stage

  defp project!(attrs) do
    p =
      Factory.create!(
        :project,
        Map.put_new(attrs, :slug, "stg-#{System.unique_integer([:positive])}")
      )

    ProjectIntent
    |> Ash.Changeset.for_create(:create, %{project_id: p.id}, authorize?: false)
    |> Ash.create!()

    p
  end

  test "labels" do
    assert Stage.label(%{environment: :live, system: false}) == "LIVE"
    assert Stage.label(%{environment: :test, system: false}) == "TEST"
    assert Stage.label(%{environment: nil, system: false}) == "TEST · UNMARKED"
    assert Stage.label(%{environment: nil, system: true}) == "PLATFORM"
  end

  test "/missions marks an unmarked project as a test site", %{conn: conn} do
    p = project!(%{name: "Unmarked Shop"})
    {:ok, view, _} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions")

    assert has_element?(
             view,
             ~s{#mission-groups a[href="/missions/#{p.slug}"]},
             "TEST · UNMARKED"
           )
  end

  test "the project page shows the stage next to its name", %{conn: conn} do
    live_p = project!(%{name: "Live Shop", environment: :live})
    test_p = project!(%{name: "Unmarked Blog"})
    conn = log_in_user(conn, Factory.create!(:admin))

    {:ok, view, _} = live(conn, ~p"/missions/#{live_p.slug}")
    assert has_element?(view, "#project-stage", "LIVE")

    {:ok, view, _} = live(conn, ~p"/missions/#{test_p.slug}")
    assert has_element?(view, "#project-stage", "TEST · UNMARKED")
  end
end
