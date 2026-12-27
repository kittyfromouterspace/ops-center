defmodule OpsCenterWeb.MissionTabsTest do
  @moduledoc """
  B-5394: the mission page has five tabs (Overview, Deploy, Runtime, Observe,
  Settings), old `?tab=` values move to the new tab and section, and each
  setting is edited in one place only.
  """

  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory

  setup %{conn: conn} do
    project =
      Factory.create!(:project, %{
        slug: "mission-tabs-#{System.unique_integer([:positive])}",
        name: "Mission Tabs"
      })

    %{conn: log_in_user(conn, Factory.create!(:admin)), project: project}
  end

  defp tab_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([role="tab"]))
    |> LazyHTML.attribute("phx-value-tab")
  end

  test "the page has exactly five tabs, none named Config", %{conn: conn, project: project} do
    {:ok, view, html} = live(conn, ~p"/missions/#{project.slug}")

    assert tab_ids(view) == ["overview", "deploy", "runtime", "observe", "settings"]
    refute html =~ ~r/>\s*CONFIG\s*</i
    refute html =~ ~r/>\s*SNAPSHOT\s*</i
  end

  @moves [
    {"overview", "overview", nil},
    {"snapshot", "overview", nil},
    {"versions", "deploy", "versions"},
    {"replicas", "deploy", "replicas"},
    {"pipeline", "deploy", "pipeline"},
    {"activity", "deploy", "activity"},
    {"config", "settings", "environment-variables"},
    {"database", "runtime", "database"},
    {"domains", "runtime", "domains"},
    {"crons", "runtime", "crons"},
    {"processes", "runtime", "processes"},
    {"traffic", "observe", "traffic"},
    {"metrics", "observe", "metrics"},
    {"logs", "observe", "logs"},
    {"settings", "settings", nil},
    {"nonsense", "overview", nil}
  ]

  for {old, tab, section} <- @moves do
    test "?tab=#{old} opens #{tab}#{if section, do: " › #{section}"}", %{
      conn: conn,
      project: project
    } do
      {:ok, view, _html} = live(conn, ~p"/missions/#{project.slug}?tab=#{unquote(old)}")

      expected =
        case unquote(section) do
          nil -> "/missions/#{project.slug}?tab=#{unquote(tab)}"
          s -> "/missions/#{project.slug}?tab=#{unquote(tab)}&section=#{s}"
        end

      if unquote(old) not in ["overview", "settings"] do
        assert_patch(view, expected)
      end

      assert has_element?(view, ~s([role="tab"].tab-active[phx-value-tab="#{unquote(tab)}"]))
    end
  end

  test "a tab change keeps the tab in the address", %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, ~p"/missions/#{project.slug}")

    view |> element(~s([role="tab"][phx-value-tab="observe"])) |> render_click()
    assert_patch(view, "/missions/#{project.slug}?tab=observe")
  end

  test "Runtime › Domains is read-only and links to Settings", %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, ~p"/missions/#{project.slug}?tab=runtime")

    assert has_element?(view, "#section-domains")
    refute has_element?(view, "#section-domains input")
    assert has_element?(view, ~s(#section-domains a[href*="tab=settings"]))
  end

  test "Settings has one section per thing to edit", %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, ~p"/missions/#{project.slug}?tab=settings")
    OpsCenterWeb.LiveAwait.await_tab(view, :settings_team)

    for id <-
          ~w(general compute-deploy source environment-variables domains environments team danger-zone) do
      assert has_element?(view, "#section-#{id}"), "missing Settings section #{id}"
    end

    # One place to edit: the domain fields live only in Settings › Domains.
    refute has_element?(view, "#section-general input[name*=domain]")
    refute has_element?(view, "#section-compute-deploy input[name*=domain]")
  end

  test "no developer text on the page", %{conn: conn, project: project} do
    for tab <- ~w(overview deploy runtime observe settings) do
      {:ok, _view, html} = live(conn, ~p"/missions/#{project.slug}?tab=#{tab}")

      refute html =~ "set_project_environment"
      refute html =~ ~r/PROJECTINTENT/i
      refute html =~ "DatabaseMonitor"
      refute html =~ "OpsCenter.Domain"
    end
  end
end
