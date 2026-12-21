defmodule OpsCenterWeb.PendingUpdatePillTest do
  @moduledoc "B-5112: a converged project with a release on its way reads UPDATING, with the reason."
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReleaseCandidate
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory

  setup do
    n = System.unique_integer([:positive])
    server = Factory.create!(:server, %{name: "pending-srv-#{n}"})

    project =
      Factory.create!(:project, %{name: "Pending Mission #{n}", slug: "pending-mission-#{n}"})

    ProjectIntent
    |> Ash.Changeset.for_create(
      :create,
      %{project_id: project.id, replica_servers: [server.name], desired_version: "old-v"},
      authorize?: false
    )
    |> Ash.create!()

    ReplicaState
    |> Ash.Changeset.for_create(
      :create,
      %{project_id: project.id, server_id: server.id, observed_version: "old-v", health: :ok},
      authorize?: false
    )
    |> Ash.create!()

    %{project: project, n: n}
  end

  defp open_release!(project, state, version) do
    %{version: version, tags: %{}}
    |> ReleaseCandidate.discover!(authorize?: false)
    |> ReleaseCandidate.record!(%{state: state, artifacts: %{project.slug => "new-v"}},
      authorize?: false
    )
  end

  test "sidebar dot and Missions pill read updating while a release awaits approval", %{
    conn: conn,
    project: project
  } do
    open_release!(project, :awaiting_approval, "v9.9.1")
    conn = log_in_user(conn, Factory.create!(:admin))

    {:ok, view, _html} = live(conn, ~p"/missions")

    assert has_element?(
             view,
             ~s(a[href="/missions/#{project.slug}"] span.cyber-status-dot.warning[title="Mission status: updating"])
           )

    assert has_element?(
             view,
             ~s(#mission-groups a[href="/missions/#{project.slug}"] .badge[title="release v9.9.1 awaiting approval"]),
             "UPDATING"
           )
  end

  test "the project page names the pending update in its Desired State card", %{
    conn: conn,
    project: project
  } do
    open_release!(project, :awaiting_approval, "v9.9.5")
    conn = log_in_user(conn, Factory.create!(:admin))

    {:ok, view, _html} = live(conn, ~p"/missions/#{project.slug}")
    OpsCenterWeb.LiveAwait.await_tab(view, :mission_data)
    html = view |> element("button[phx-value-tab=snapshot]") |> render_click()

    assert html =~ "Pending update"
    assert html =~ "release v9.9.5 awaiting approval"
  end

  test "Mission Control shows the open release step by step", %{conn: conn} do
    for slug <- ~w(fusebox build_agent ops_center) do
      Factory.create!(:project, %{name: slug, slug: slug})
    end

    %{version: "v9.9.6", tags: %{}}
    |> ReleaseCandidate.discover!(authorize?: false)
    |> ReleaseCandidate.record!(
      %{
        state: :rolling_out,
        artifacts: %{"fusebox" => "a", "build_agent" => "b", "ops_center" => "c"},
        steps: %{"fusebox" => %{"state" => "done"}, "build_agent" => %{"state" => "applied"}}
      },
      authorize?: false
    )

    {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/")

    line = view |> element("#release-strip") |> render()
    assert line =~ "v9.9.6"
    assert line =~ "fusebox ✓"
    assert line =~ "build_agent rolling out"
    assert line =~ "ops_center waiting"
  end

  test "Mission Control has no release line when no release is open", %{conn: conn} do
    {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/")
    refute has_element?(view, "#release-strip")
  end

  test "a finished release leaves the project green", %{conn: conn, project: project} do
    open_release!(project, :done, "v9.9.2")
    conn = log_in_user(conn, Factory.create!(:admin))

    {:ok, view, _html} = live(conn, ~p"/missions")

    assert has_element?(
             view,
             ~s(a[href="/missions/#{project.slug}"] span.cyber-status-dot.online[title="Mission status: ok"])
           )
  end
end
