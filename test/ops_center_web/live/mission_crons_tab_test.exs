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
  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.CronRunner

  require Ash.Query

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

    assert html =~ "No crons yet"
    assert html =~ "set_cron"
    assert html =~ "New cron"
  end

  describe "administration" do
    setup %{conn: conn, project: p} do
      {:ok, view, _} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions/#{p.slug}?tab=crons")

      %{view: view}
    end

    defp audit_types(project) do
      OperatorAction
      |> Ash.Query.filter(project_id == ^project.id)
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.action_type)
    end

    test "an admin creates a cron with every field; audited like MCP", %{view: view, project: p} do
      view |> element("button[phx-click=cron_new]") |> render_click()
      assert has_element?(view, "#cron-form")

      html =
        view
        |> form("#cron-form",
          cron: %{
            name: "report",
            schedule: "30 6 * * 1",
            timezone: "Europe/Berlin",
            method: "get",
            path: "/api/cron/report",
            secret_env: "",
            auth_header: "x-cron-key",
            timeout_s: "120",
            overlap: "allow",
            catch_up: "latest",
            catch_up_window_s: "7200",
            retry: "true",
            paused: "false",
            public: "true",
            alert_on_skip: "false"
          }
        )
        |> render_submit()

      assert %{
               schedule: "30 6 * * 1",
               timezone: "Europe/Berlin",
               method: :get,
               path: "/api/cron/report",
               secret_env: nil,
               auth_header: "x-cron-key",
               timeout_s: 120,
               overlap: :allow,
               catch_up: :latest,
               catch_up_window_s: 7200,
               retry: true,
               paused: false,
               public: true,
               alert_on_skip: false
             } = cron_named(p, "report")

      assert html =~ "report created"
      refute has_element?(view, "#cron-form")
      assert html =~ "/api/cron/report"
      assert html =~ "skips quiet"
      assert :cron_set in audit_types(p)
    end

    test "editing prefills the form, keeps the name and saves changes", %{view: view, cron: c} do
      view |> element("button[phx-click=cron_edit][phx-value-name=nightly]") |> render_click()

      assert view |> element("#cron-form input[name='cron[schedule]']") |> render() =~ "0 3 * * *"
      assert view |> element("#cron-form input[name='cron[name]'][readonly]") |> has_element?()

      view
      |> form("#cron-form", cron: %{schedule: "15 4 * * *", timeout_s: "90"})
      |> render_submit()

      assert %{schedule: "15 4 * * *", timeout_s: 90, timezone: "Europe/Rome"} =
               Ash.get!(Cron, c.id, authorize?: false)
    end

    test "set_cron's warnings show as a warning flash", %{view: view} do
      view |> element("button[phx-click=cron_new]") |> render_click()

      html =
        view
        |> form("#cron-form",
          cron: %{name: "nosecret", schedule: "* * * * *", path: "/api/cron/x"}
        )
        |> render_submit()

      assert html =~ "no secret_env"
    end

    test "a refusal keeps the form open and shows the reason", %{view: view, project: p} do
      view |> element("button[phx-click=cron_new]") |> render_click()

      html =
        view
        |> form("#cron-form", cron: %{name: "bad", schedule: "often", path: "/api/cron/x"})
        |> render_submit()

      # B-5396: one plain line, not Ash's error dump or the MCP tool's name.
      assert has_element?(view, "#cron-form-error", ~s(Not saved: invalid schedule "often"))
      refute html =~ "set_cron refused"
      refute html =~ "Bread Crumbs"
      refute html =~ "Invalid Error"
      assert has_element?(view, "#cron-form")
      assert cron_named(p, "bad") == nil
    end

    test "delete asks for confirmation and removes the cron; audited", %{
      view: view,
      project: p,
      cron: c
    } do
      button = element(view, "button[phx-click=cron_delete][phx-value-name=nightly]")
      assert render(button) =~ "data-confirm"
      render_click(button)

      assert Cron |> Ash.get(c.id, authorize?: false) |> elem(0) == :error
      refute render(view) =~ "/api/cron/nightly"
      assert :cron_delete in audit_types(p)
    end

    test "history lists recent runs without response bodies", %{view: view, cron: c} do
      run =
        CronRun.start!(
          %{
            cron_id: c.id,
            project_id: c.project_id,
            slot_at: ~U[2026-12-22 02:00:00Z],
            status: :running,
            started_at: ~U[2026-12-22 02:00:01Z]
          },
          authorize?: false
        )

      CronRun.finish!(run, %{status: :failed, http_status: 503, error: "http 503"}, authorize?: false)

      html =
        view
        |> element("button[phx-click=cron_history][phx-value-name=nightly]")
        |> render_click()

      assert has_element?(view, "#cron-history-nightly")
      history = view |> element("#cron-history-nightly") |> render()
      assert history =~ "2026-12-22 02:00"
      assert history =~ "503"
      assert history =~ "http 503"
      assert history =~ "2026-12-23 02:00"
      refute html =~ "response body"

      view |> element("button[phx-click=cron_history][phx-value-name=nightly]") |> render_click()
      refute has_element?(view, "#cron-history-nightly")
    end
  end

  describe "kinds and sources (cron batch: B-42, B-43, B-44)" do
    setup %{conn: conn, project: p} do
      cron!(p, %{name: "export", kind: :checkin, path: nil, grace_s: 600})

      cron!(p, %{
        name: "scheduler",
        kind: :command,
        path: nil,
        command: ["php", "artisan", "schedule:run"]
      })

      cron!(p, %{name: "from-file", path: "/api/cron/file", source: :file})

      {:ok, view, html} =
        conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions/#{p.slug}?tab=crons")

      %{view: view, html: html}
    end

    test "each kind shows what it runs", %{html: html} do
      assert html =~ "check-in (grace 600s)"
      assert html =~ "$ php artisan schedule:run"
      assert html =~ "/api/cron/file"
    end

    test "a check-in cron has no Run now; a command cron does", %{view: view} do
      refute has_element?(view, "button[phx-click=cron_run_now][phx-value-name=export]")
      assert has_element?(view, "button[phx-click=cron_run_now][phx-value-name=scheduler]")
      assert has_element?(view, "button[phx-click=cron_pause][phx-value-name=export]")
    end

    test "a file-managed cron keeps run, pause and resume but not edit or delete", %{view: view} do
      assert has_element?(view, "button[phx-click=cron_run_now][phx-value-name=from-file]")
      assert has_element?(view, "button[phx-click=cron_pause][phx-value-name=from-file]")
      refute has_element?(view, "button[phx-click=cron_edit][phx-value-name=from-file]")
      refute has_element?(view, "button[phx-click=cron_delete][phx-value-name=from-file]")
      assert render(view) =~ "cron.yml"
    end

    test "the form creates a check-in cron with its grace", %{view: view, project: p} do
      view |> element("button[phx-click=cron_new]") |> render_click()

      view
      |> form("#cron-form",
        cron: %{name: "backup", schedule: "0 2 * * *", kind: "checkin", path: "", grace_s: "1200"}
      )
      |> render_submit()

      assert %{kind: :checkin, path: nil, grace_s: 1200, command: nil} = cron_named(p, "backup")
    end

    test "the form creates a command cron from one argument per line", %{view: view, project: p} do
      view |> element("button[phx-click=cron_new]") |> render_click()

      view
      |> form("#cron-form",
        cron: %{
          name: "queue-prune",
          schedule: "15 * * * *",
          kind: "command",
          path: "",
          command: "php\nartisan\n  queue:prune-failed  \n\n"
        }
      )
      |> render_submit()

      assert %{kind: :command, path: nil, command: ["php", "artisan", "queue:prune-failed"]} =
               cron_named(p, "queue-prune")
    end

    test "editing a command cron prefills its argv one per line", %{view: view} do
      view |> element("button[phx-click=cron_edit][phx-value-name=scheduler]") |> render_click()
      assert render(view) =~ "php\nartisan\nschedule:run"
    end
  end

  describe "a project member who is not an admin" do
    setup %{conn: conn, project: p} do
      user =
        :user
        |> Factory.create!()
        |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
        |> Ash.update!()

      ProjectMembership.add_member!(%{project_id: p.id, user_id: user.id, role: :member},
        authorize?: false
      )

      {:ok, view, html} = conn |> log_in_user(user) |> live(~p"/missions/#{p.slug}?tab=crons")
      %{view: view, html: html}
    end

    test "sees crons and history but no controls", %{view: view, html: html} do
      assert html =~ "nightly"
      refute html =~ "New cron"
      refute has_element?(view, "button[phx-click=cron_edit]")
      refute has_element?(view, "button[phx-click=cron_delete]")
      refute has_element?(view, "button[phx-click=cron_run_now]")

      view |> element("button[phx-click=cron_history][phx-value-name=nightly]") |> render_click()
      assert has_element?(view, "#cron-history-nightly")
    end

    test "a forged write event is refused by the CronControl policy", %{
      view: view,
      project: p,
      cron: c
    } do
      html =
        view
        |> with_target("#mission-crons")
        |> render_click("cron_delete", %{"name" => "nightly"})

      assert html =~ "Only admins can change crons."
      assert {:ok, _} = Ash.get(Cron, c.id, authorize?: false)

      html =
        view
        |> with_target("#mission-crons")
        |> render_submit("cron_save", %{
          "cron" => %{"name" => "sneaky", "schedule" => "* * * * *", "path" => "/x"}
        })

      assert html =~ "Only admins can change crons."
      assert cron_named(p, "sneaky") == nil
    end
  end

  defp cron_named(project, name) do
    Cron
    |> Ash.Query.filter(project_id == ^project.id and name == ^name)
    |> Ash.read_one!(authorize?: false)
  end
end
