defmodule OpsCenterWeb.MissionProcessesTabTest do
  @moduledoc """
  B-46: the PROCESSES tab. Admins get Restart / Pause / Resume, which go through
  ProcessControl and leave the same OperatorAction rows as MCP.
  """
  use OpsCenterWeb.ConnCase, async: false

  import OpsCenter.CronFixtures
  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.BackgroundProcess
  alias OpsCenter.Domain.BackgroundProcessState
  alias OpsCenter.Factory

  setup do
    project = project!()

    bp =
      BackgroundProcess.upsert!(
        %{
          project_id: project.id,
          name: "queue-default",
          argv: ["php", "artisan", "queue:work"],
          processes: 2
        },
        authorize?: false
      )

    BackgroundProcessState.record!(
      %{
        project_id: project.id,
        server_name: "host-a",
        process_name: "queue-default",
        supervisor: :up,
        desired: 2,
        running: 1,
        restarts: 7,
        failed: 6,
        flapping: true,
        reported_at: DateTime.utc_now()
      },
      authorize?: false
    )

    %{project: project, bp: bp}
  end

  test "shows the declaration and the per-server state", %{conn: conn, project: p} do
    {:ok, _view, html} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions/#{p.slug}?tab=processes")

    assert html =~ "PROCESSES"
    assert html =~ "queue-default"
    assert html =~ "php artisan queue:work"
    assert html =~ "1/2"
    assert html =~ "host-a"
    assert html =~ "FLAPPING"
  end

  test "an admin can restart, pause and resume", %{conn: conn, project: p, bp: bp} do
    {:ok, view, _} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions/#{p.slug}?tab=processes")

    view
    |> element("button[phx-click=process_restart][phx-value-name=queue-default]")
    |> render_click()

    assert Ash.get!(BackgroundProcess, bp.id, authorize?: false).gen == 1

    view
    |> element("button[phx-click=process_pause][phx-value-name=queue-default]")
    |> render_click()

    assert Ash.get!(BackgroundProcess, bp.id, authorize?: false).paused
    assert render(view) =~ "PAUSED"

    view
    |> element("button[phx-click=process_resume][phx-value-name=queue-default]")
    |> render_click()

    refute Ash.get!(BackgroundProcess, bp.id, authorize?: false).paused
  end

  test "an empty project says how to add one", %{conn: conn} do
    other = project!()

    {:ok, _view, html} =
      conn
      |> log_in_user(Factory.create!(:admin))
      |> live(~p"/missions/#{other.slug}?tab=processes")

    assert html =~ "set_process"
  end
end
