defmodule OpsCenterWeb.DeploymentVmEventsTest do
  @moduledoc """
  B-5396: the deployment page showed VM events only while the status was
  `:pending` or `:running`. `:running` is not a deployment status, so the
  events stopped as soon as the build started.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory

  defp open(conn, status) do
    project = Factory.create!(:project)
    deployment = Factory.create!(:deployment, %{project_id: project.id, status: status})

    {:ok, view, _} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/deployments/#{deployment.id}")

    send(view.pid, {:fusebox_vm_events, %{event: :started, vm_name: "vm-b5396", payload: %{}}})
    view
  end

  test "VM events show while a deployment is building or deploying", %{conn: conn} do
    for status <- [:pending, :building, :deploying] do
      view = open(conn, status)
      assert has_element?(view, "#vm-events", "vm-b5396"), "no VM events while #{status}"
    end
  end

  test "VM events are not added to a finished deployment", %{conn: conn} do
    for status <- [:completed, :failed] do
      refute has_element?(open(conn, status), "#vm-events")
    end
  end
end
