defmodule OpsCenterWeb.AppMetricsLiveTest do
  @moduledoc """
  B-3252: the METRICS tab shows a project's private metrics only to someone
  allowed into that mission (MissionLive.require_project_access/2: platform
  admins and users, plus the project's members). A mission user of ANOTHER
  project never gets the page.
  """

  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.AppMetrics
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Runtime.Metrics

  defp mission_user do
    :user
    |> Factory.create!()
    |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
    |> Ash.update!()
  end

  defp seed(slug) do
    payload =
      Metrics.build_payload(
        [
          %{name: "mrr_cents", kind: :gauge, value: 129_900, unit: "cents"},
          %{name: "users", kind: :gauge, value: 7, labels: %{tier: "pro"}},
          %{name: "beam_process_count", kind: :gauge, value: 321}
        ],
        DateTime.utc_now()
      )

    {:ok, _} = AppMetrics.record({slug, "server4", ""}, payload, DateTime.utc_now())
  end

  test "an admin sees the project's own metrics first and BEAM folded away", %{conn: conn} do
    project = Factory.create!(:project, %{slug: "amv-#{System.unique_integer([:positive])}"})
    seed(project.slug)

    {:ok, view, _html} =
      conn
      |> log_in_user(Factory.create!(:admin))
      |> live(~p"/missions/#{project.slug}?tab=metrics")

    html = OpsCenterWeb.LiveAwait.await_html(view, :metrics)

    assert has_element?(view, "#metrics-own")
    assert html =~ "mrr_cents"
    assert html =~ "1299.00"
    assert html =~ "tier=pro"
    assert has_element?(view, "#metrics-library")
    refute has_element?(view, "#metrics-empty")
  end

  test "no pushes yet explains what a project needs, instead of an empty table", %{conn: conn} do
    project = Factory.create!(:project, %{slug: "amv-e-#{System.unique_integer([:positive])}"})

    {:ok, view, _html} =
      conn
      |> log_in_user(Factory.create!(:admin))
      |> live(~p"/missions/#{project.slug}?tab=metrics")

    html = OpsCenterWeb.LiveAwait.await_html(view, :metrics)

    assert html =~ "No metrics received"
    assert html =~ "CAPABILITY_GRANTS"
  end

  test "a member mission user sees their own project's metrics", %{conn: conn} do
    project = Factory.create!(:project, %{slug: "amv-m-#{System.unique_integer([:positive])}"})
    seed(project.slug)
    user = mission_user()

    ProjectMembership.add_member!(%{project_id: project.id, user_id: user.id, role: :member},
      authorize?: false
    )

    {:ok, view, _html} =
      conn |> log_in_user(user) |> live(~p"/missions/#{project.slug}?tab=metrics")

    assert OpsCenterWeb.LiveAwait.await_html(view, :metrics) =~ "mrr_cents"
  end

  test "a mission user of another project is turned away before anything is read", %{conn: conn} do
    project = Factory.create!(:project, %{slug: "amv-x-#{System.unique_integer([:positive])}"})
    seed(project.slug)

    assert {:error, {_kind, %{to: "/missions"}}} =
             conn
             |> log_in_user(mission_user())
             |> live(~p"/missions/#{project.slug}?tab=metrics")
  end

  describe "user-development trends (B-3244)" do
    test "KPI charts and tiles render from the daily history", %{conn: conn} do
      project = Factory.create!(:project, %{slug: "amv-t-#{System.unique_integer([:positive])}"})
      today = Date.utc_today()

      for {offset, users, dau, mau} <- [{-2, 40, 4, 20}, {-1, 45, 5, 22}, {0, 50, 6, 24}] do
        at = DateTime.new!(Date.add(today, offset), ~T[12:00:00], "Etc/UTC")

        payload =
          Metrics.build_payload(
            [
              %{name: "users_total", kind: :gauge, value: users},
              %{name: "active_users", kind: :gauge, value: dau, labels: %{window: "day"}},
              %{name: "active_users", kind: :gauge, value: mau, labels: %{window: "month"}},
              %{
                name: "subscribers",
                kind: :gauge,
                value: 3,
                labels: %{blog: "lnz", status: "confirmed"}
              }
            ],
            at
          )

        {:ok, _} = AppMetrics.record({project.slug, "server4", ""}, payload, at)
        {:ok, _} = AppMetrics.fold_day(Date.add(today, offset))
      end

      {:ok, view, _html} =
        conn
        |> log_in_user(Factory.create!(:admin))
        |> live(~p"/missions/#{project.slug}?tab=metrics")

      html = OpsCenterWeb.LiveAwait.await_html(view, :metrics)

      assert has_element?(view, "#kpi-users svg path.tv-line-1")
      assert has_element?(view, "#kpi-active-users")
      refute has_element?(view, "#kpi-paying-users")
      assert has_element?(view, "#kpi-tile-users", "50")
      assert has_element?(view, "#kpi-tile-users", "+10 over the range")
      assert has_element?(view, "#kpi-tile-stickiness", "25%")
      assert html =~ "blog=lnz,status=confirmed"
      refute has_element?(view, "#metrics-trends-empty")

      view |> element("button[phx-value-range=\"1y\"]") |> render_click()
      # B-3314: range changes reload metrics in the background.
      html = OpsCenterWeb.LiveAwait.await_html(view, :metrics)
      assert html =~ "365 days"
    end

    test "page views chart the day's total across routes (B-3245)", %{conn: conn} do
      project = Factory.create!(:project, %{slug: "amv-p-#{System.unique_integer([:positive])}"})
      today = Date.utc_today()

      for {server, home, post} <- [{"server4", 30, 5}, {"server5", 10, 2}] do
        at = DateTime.new!(today, ~T[12:00:00], "Etc/UTC")

        payload =
          Metrics.build_payload(
            [
              %{
                name: "page_views",
                kind: :gauge,
                value: home,
                scope: :replica,
                labels: %{route: "/"}
              },
              %{
                name: "page_views",
                kind: :gauge,
                value: post,
                scope: :replica,
                labels: %{route: "/posts/:slug"}
              },
              %{name: "visitors", kind: :gauge, value: 4, scope: :replica}
            ],
            at
          )

        {:ok, _} = AppMetrics.record({project.slug, server, ""}, payload, at)
      end

      {:ok, _} = AppMetrics.fold_day(today)

      {:ok, view, _html} =
        conn
        |> log_in_user(Factory.create!(:admin))
        |> live(~p"/missions/#{project.slug}?tab=metrics")

      OpsCenterWeb.LiveAwait.await_tab(view, :metrics)

      # Replicas summed (40 + 7), then routes summed.
      assert has_element?(view, "#kpi-tile-page-views", "47")
      assert has_element?(view, "#kpi-page-views")
    end

    test "a project with no history says it is not reporting, not zeros", %{conn: conn} do
      project = Factory.create!(:project, %{slug: "amv-n-#{System.unique_integer([:positive])}"})

      {:ok, view, _html} =
        conn
        |> log_in_user(Factory.create!(:admin))
        |> live(~p"/missions/#{project.slug}?tab=metrics")

      OpsCenterWeb.LiveAwait.await_tab(view, :metrics)

      assert has_element?(view, "#metrics-trends-empty", "Not reporting yet")
      refute has_element?(view, "[id^=kpi-tile-]")
    end
  end
end
