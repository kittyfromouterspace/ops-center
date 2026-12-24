defmodule OpsCenterWeb.MissionsEnvironmentPairTest do
  @moduledoc "B-5260: a linked test/live pair is one row on /missions."
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Environments
  alias OpsCenter.Factory

  defp project!(attrs) do
    p = Factory.create!(:project, attrs)

    ProjectIntent
    |> Ash.Changeset.for_create(:create, %{project_id: p.id}, authorize?: false)
    |> Ash.create!()

    p
  end

  setup do
    t = project!(%{name: "Shop test"})
    l = project!(%{name: "Shop"})
    {:ok, _} = Environments.link(t.slug, l.slug)
    %{t: t, l: l}
  end

  test "an admin sees one row for the pair, opening live, marked LIVE + TEST", %{
    conn: conn,
    t: t,
    l: l
  } do
    {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions")

    assert has_element?(view, ~s{#mission-groups a[href="/missions/#{l.slug}"]}, "LIVE + TEST")
    refute has_element?(view, ~s{#mission-groups a[href="/missions/#{t.slug}"]})
  end

  test "a member of the test project only still sees it", %{conn: conn, t: t, l: l} do
    user =
      :user
      |> Factory.create!()
      |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
      |> Ash.update!()

    ProjectMembership.add_member!(%{project_id: t.id, user_id: user.id, role: :member},
      authorize?: false
    )

    {:ok, view, _html} = conn |> log_in_user(user) |> live(~p"/missions")
    assert has_element?(view, ~s{#mission-groups a[href="/missions/#{t.slug}"]}, "TEST")
    refute has_element?(view, ~s{#mission-groups a[href="/missions/#{l.slug}"]})
  end
end
