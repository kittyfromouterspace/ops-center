defmodule OpsCenterWeb.MissionCronsTabTest do
  @moduledoc """
  B-21: the CRONS tab on the project page. Everyone who can open the project
  sees its crons; only admins get Run now / Pause / Resume, and those go
  through CronControl so they leave the same OperatorAction rows as MCP.
  """
  use OpsCenterWeb.ConnCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import OpsCenter.CronFixtures
  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.CronRun
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.CronRunner

  setup do
    project = project!()

    cron =
      cron!(project, %{
        name: "nightly",
        schedule: "0 3 * * *",
        timezone: "Europe/Rome",
        path: "/api/cron/nightly"
      })

    CronRun.start!(
      %{
        cron_id: cron.id,
        project_id: project.id,
        slot_at: ~U[2026-12-23 02:00:00Z],
        status: :failed,
        started_at: ~U[2026-12-23 02:00:01Z]
      },
      authorize?: false
    )

    %{project: project, cron: cron}
  end

  test "lists crons with schedule, next run and the last run", %{conn: conn, project: p} do
    {:ok, _view, html} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions/#{p.slug}?tab=crons")

    assert html =~ "CRONS"
    assert html =~ "nightly"
    assert html =~ "/api/cron/nightly"
    assert html =~ "0 3 * * *"
    assert html =~ "Europe/Rome"
    assert html =~ "failed"
  end

  test "an admin can pause, resume and run now", %{conn: conn, project: p, cron: c} do
    {:ok, view, _} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions/#{p.slug}?tab=crons")

    view |> element("button[phx-click=cron_pause][phx-value-name=nightly]") |> render_click()
    assert Ash.get!(Cron, c.id, authorize?: false).paused
    assert render(view) =~ "PAUSED"

    view |> element("button[phx-click=cron_resume][phx-value-name=nightly]") |> render_click()
    refute Ash.get!(Cron, c.id, authorize?: false).paused

    view |> element("button[phx-click=cron_run_now][phx-value-name=nightly]") |> render_click()
    assert_enqueued(worker: CronRunner, args: %{"cron_id" => c.id, "trigger" => "manual"})
  end

  test "an empty project says how to add one", %{conn: conn} do
    other = project!()

    {:ok, _view, html} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions/#{other.slug}?tab=crons")

    assert html =~ "set_cron"
  end
end
