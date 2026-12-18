defmodule OpsCenterWeb.SidebarMissionStatusTest do
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory

  test "mission sidebar dots use mission control roll-up status", %{conn: conn} do
    admin = Factory.create!(:admin)
    server = Factory.create!(:server, %{name: "sidebar-status-server"})

    ok_project =
      Factory.create!(:project, %{
        name: "Sidebar Healthy Mission",
        slug: "sidebar-healthy-mission"
      })

    drift_project =
      Factory.create!(:project, %{
        name: "Sidebar Drift Mission",
        slug: "sidebar-drift-mission"
      })

    create_intent!(ok_project.id, server.name, "ok-version")
    create_intent!(drift_project.id, server.name, "desired-version")

    create_replica!(ok_project.id, server.id, "ok-version")
    create_replica!(drift_project.id, server.id, "old-version")

    {:ok, view, _html} =
      conn
      |> log_in_user(admin)
      |> live(~p"/")

    assert has_element?(
             view,
             ~s(a[href="/missions/#{ok_project.slug}"] span.cyber-status-dot.online[title="Mission status: ok"])
           )

    assert has_element?(
             view,
             ~s(a[href="/missions/#{drift_project.slug}"] span.cyber-status-dot.warning[title="Mission status: drift"])
           )
  end

  defp create_intent!(project_id, server_name, desired_version) do
    ProjectIntent
    |> Ash.Changeset.for_create(
      :create,
      %{project_id: project_id, replica_servers: [server_name], desired_version: desired_version},
      authorize?: false
    )
    |> Ash.create!()
  end

  defp create_replica!(project_id, server_id, observed_version) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project_id,
        server_id: server_id,
        observed_version: observed_version,
        health: :ok
      },
      authorize?: false
    )
    |> Ash.create!()
  end
end
