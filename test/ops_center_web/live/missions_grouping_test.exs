defmodule OpsCenterWeb.MissionsGroupingTest do
  @moduledoc "B-310, moved to /missions in B-2495 (b): a family collapses to one row; expands on click."
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory

  test "family collapses to one header; expand reveals members; ungrouped stays top-level", %{
    conn: conn
  } do
    admin = Factory.create!(:admin)
    n = System.unique_integer([:positive])

    _m1 =
      Factory.create!(:project, %{
        slug: "famweb-#{n}",
        name: "Fam Web #{n}",
        mission_group: "famgrp#{n}"
      })

    _m2 =
      Factory.create!(:project, %{
        slug: "faming-#{n}",
        name: "Fam Ingest #{n}",
        mission_group: "famgrp#{n}"
      })

    _solo = Factory.create!(:project, %{slug: "solo-#{n}", name: "Solo Mission #{n}"})

    {:ok, view, html} = conn |> log_in_user(admin) |> live(~p"/missions")

    # Group header present (titleized), and
    # the ungrouped mission renders top-level.
    assert html =~ "Famgrp#{n}"
    assert html =~ "Solo Mission #{n}"

    # Collapsed: the member's Roll-up card (link to its mission) is absent.
    # (Count hrefs so a sidebar link to the same slug doesn't mask the toggle.)
    member_href = "/missions/famweb-#{n}"
    before_count = occurrences(html, member_href)

    # Expand the group → the member's Roll-up card appears.
    html2 = view |> element("button[phx-value-family=famgrp#{n}]") |> render_click()
    assert occurrences(html2, member_href) > before_count
    assert html2 =~ "Fam Web #{n}"
  end

  test "Mission Control no longer carries the roll-up; it links to /missions", %{conn: conn} do
    admin = Factory.create!(:admin)
    n = System.unique_integer([:positive])

    Factory.create!(:project, %{
      slug: "mcfam-#{n}",
      name: "MC Fam #{n}",
      mission_group: "mcgrp#{n}"
    })

    {:ok, _view, html} = conn |> log_in_user(admin) |> live(~p"/")

    refute html =~ ~s(id="all-missions")
    refute html =~ "Mcgrp#{n}"
    assert html =~ ~s(id="all-missions-link")
  end

  test "a mission user sees only their own missions, grouped", %{conn: conn} do
    user =
      :user
      |> Factory.create!()
      |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
      |> Ash.update!()

    n = System.unique_integer([:positive])

    mine =
      Factory.create!(:project, %{slug: "mine-#{n}", name: "Mine #{n}", mission_group: "ugrp#{n}"})

    Factory.create!(:project, %{
      slug: "theirs-#{n}",
      name: "Theirs #{n}",
      mission_group: "ugrp#{n}"
    })

    ProjectMembership.add_member!(
      %{project_id: mine.id, user_id: user.id, role: :member},
      authorize?: false
    )

    {:ok, view, html} = conn |> log_in_user(user) |> live(~p"/missions")

    assert html =~ "Ugrp#{n}"
    assert html =~ "(1)"
    html2 = view |> element("button[phx-value-family=ugrp#{n}]") |> render_click()
    assert html2 =~ "Mine #{n}"
    refute html2 =~ "Theirs #{n}"
  end

  test "a mission user's healthy mission reads OK, not DOWN, with no legacy vm rows", %{
    conn: conn
  } do
    user =
      :user
      |> Factory.create!()
      |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
      |> Ash.update!()

    n = System.unique_integer([:positive])
    server = Factory.create!(:server, %{name: "mu-srv-#{n}"})
    mine = Factory.create!(:project, %{slug: "mu-ok-#{n}", name: "MU OK #{n}"})

    ProjectMembership.add_member!(
      %{project_id: mine.id, user_id: user.id, role: :member},
      authorize?: false
    )

    OpsCenter.Domain.ProjectIntent
    |> Ash.Changeset.for_create(
      :create,
      %{project_id: mine.id, replica_servers: [server.name], desired_version: "v1"},
      authorize?: false
    )
    |> Ash.create!()

    OpsCenter.Domain.ReplicaState
    |> Ash.Changeset.for_create(
      :create,
      %{project_id: mine.id, server_id: server.id, observed_version: "v1", health: :ok},
      authorize?: false
    )
    |> Ash.create!()

    {:ok, _view, html} = conn |> log_in_user(user) |> live(~p"/missions")

    assert html =~ "MU OK #{n}"
    assert html =~ ">OK<"
    refute html =~ ">DOWN<"
  end

  defp occurrences(html, needle), do: length(String.split(html, needle)) - 1
end
