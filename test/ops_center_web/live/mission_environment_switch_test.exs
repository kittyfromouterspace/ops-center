defmodule OpsCenterWeb.MissionEnvironmentSwitchTest do
  @moduledoc """
  B-5260: a test and a live project of one product share a TEST | LIVE switch
  on the mission page, with each side's version and whether live is behind.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Environments
  alias OpsCenter.Factory

  require Ash.Query

  defp project!(attrs \\ %{}), do: Factory.create!(:project, attrs)

  defp set_version(project, hash) do
    case ProjectIntent
         |> Ash.Query.filter(project_id == ^project.id)
         |> Ash.read_one!(authorize?: false) do
      nil ->
        ProjectIntent
        |> Ash.Changeset.for_create(:create, %{project_id: project.id, desired_version: hash}, authorize?: false)
        |> Ash.create!()

      intent ->
        intent
        |> Ash.Changeset.for_update(:update, %{desired_version: hash}, authorize?: false)
        |> Ash.update!()
    end
  end

  defp linked_pair do
    t = project!(%{name: "Shop"})
    l = project!(%{name: "Shop"})
    {:ok, _} = Environments.link(t.slug, l.slug)
    {t, l}
  end

  setup %{conn: conn} do
    %{conn: log_in_user(conn, Factory.create!(:admin))}
  end

  test "both slugs of a pair show the switch, with the current side active", %{conn: conn} do
    {t, l} = linked_pair()

    {:ok, view, _html} = live(conn, ~p"/missions/#{t.slug}")
    assert has_element?(view, "[data-env-switch] [data-env=test][aria-current=page]")
    assert has_element?(view, ~s{[data-env-switch] a[data-env=live][href="/missions/#{l.slug}"]})

    {:ok, view, _html} = live(conn, ~p"/missions/#{l.slug}")
    assert has_element?(view, "[data-env-switch] [data-env=live][aria-current=page]")
    assert has_element?(view, ~s{[data-env-switch] a[data-env=test][href="/missions/#{t.slug}"]})
  end

  # B-64: the switch keeps the open tab, so on LOGS it shows the other
  # member's logs; the logs panel says which environment it shows.
  test "on the LOGS tab the switch opens the other side's LOGS tab", %{conn: conn} do
    {t, l} = linked_pair()

    {:ok, view, _html} = live(conn, ~p"/missions/#{t.slug}?tab=logs")

    assert has_element?(
             view,
             ~s{[data-env-switch] a[data-env=live][href="/missions/#{l.slug}?tab=logs"]}
           )

    assert view |> element("[data-logs-env]") |> render() =~ "TEST"

    {:ok, view, _html} = live(conn, ~p"/missions/#{l.slug}?tab=logs")

    assert has_element?(
             view,
             ~s{[data-env-switch] a[data-env=test][href="/missions/#{t.slug}?tab=logs"]}
           )

    assert view |> element("[data-logs-env]") |> render() =~ "LIVE"
  end

  test "the logs panel queries the same project match as get_vm_logs" do
    query =
      OpsCenterWeb.MissionLive.sigint_build_query("example_app_test", %{
        level: "error",
        search: ""
      })

    assert query =~ OpsCenter.Domain.FleetStatus.project_logs_match("example_app_test")
    assert query =~ "level:error"
  end

  test "shows each side's version and flags live behind test", %{conn: conn} do
    {t, l} = linked_pair()
    set_version(t, String.duplicate("b", 64))
    set_version(l, String.duplicate("a", 64))

    {:ok, view, _html} = live(conn, ~p"/missions/#{l.slug}")
    assert view |> element("[data-env-switch] [data-env=test]") |> render() =~ "bbbbbbbbbbbb"
    assert view |> element("[data-env-switch] [data-env=live]") |> render() =~ "aaaaaaaaaaaa"
    assert has_element?(view, "[data-env-switch] [data-env-behind]")
    # B-5262: for an operator it links to the promote panel.
    assert has_element?(
             view,
             ~s{[data-env-switch] a[data-env-behind][href="/missions/#{l.slug}/environments"]}
           )

    set_version(l, String.duplicate("b", 64))
    {:ok, view, _html} = live(conn, ~p"/missions/#{l.slug}")
    refute has_element?(view, "[data-env-switch] [data-env-behind]")
  end

  test "a test project without live offers Go live", %{conn: conn} do
    t = project!(%{environment: :test})
    {:ok, view, _html} = live(conn, ~p"/missions/#{t.slug}")
    assert has_element?(view, "[data-env-switch] [data-env=live][data-env-missing]", "Go live")

    assert has_element?(
             view,
             ~s{[data-env-switch] a[data-env=live][href="/missions/#{t.slug}/environments"]}
           )
  end

  test "a live project without test offers Add test environment", %{conn: conn} do
    l = project!(%{environment: :live})
    {:ok, view, _html} = live(conn, ~p"/missions/#{l.slug}")

    assert has_element?(
             view,
             "[data-env-switch] [data-env=test][data-env-missing]",
             "Add test environment"
           )
  end

  test "a project without an environment has no switch, only the setup link", %{conn: conn} do
    p = project!()
    {:ok, view, _html} = live(conn, ~p"/missions/#{p.slug}")
    refute has_element?(view, "[data-env-switch]")
    assert has_element?(view, ~s{a[data-env-setup][href="/missions/#{p.slug}/environments"]})
  end

  test "a member of one side only doesn't see the other side's details", %{conn: _conn} do
    {t, l} = linked_pair()
    set_version(l, String.duplicate("c", 64))

    user =
      :user
      |> Factory.create!()
      |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
      |> Ash.update!()

    ProjectMembership.add_member!(%{project_id: t.id, user_id: user.id, role: :member},
      authorize?: false
    )

    conn = log_in_user(build_conn(), user)
    {:ok, view, _html} = live(conn, ~p"/missions/#{t.slug}")

    live_side = view |> element("[data-env-switch] [data-env=live]") |> render()
    refute live_side =~ "cccccccccccc"
    refute live_side =~ ~s{href="/missions/#{l.slug}"}
    assert live_side =~ "no access"
  end
end
