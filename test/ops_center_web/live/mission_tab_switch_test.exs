defmodule OpsCenterWeb.MissionTabSwitchTest do
  @moduledoc """
  B-3308: the mission workspace must survive the PROGRESS ⇄ LOGS tab switch.

  The regression report was "switching to the logging page and back to the
  overview crashes the LiveView". Three defects were found in that path:

    * the 120 s progress refresh stopped re-arming itself as soon as another
      tab was showing, so PROGRESS silently froze for the rest of the session;
    * returning to PROGRESS reused the stale readout instead of re-reading;
    * MissionLive had no catch-all `handle_info/2`, so any new broadcast or a
      late task message crashed the whole workspace (the other LiveViews
      already guard this).

  B-3314 moved every tab read into Task.Supervisor, so these tests also pin
  the async behaviour: stale results are dropped, slow loads are logged, and
  a broadcast arriving mid-load cannot clobber the workspace.
  """

  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogItem

  defp project do
    Factory.create!(:project, %{
      slug: "tab-switch-#{System.unique_integer([:positive])}",
      name: "Tab Switch"
    })
  end

  defp mission_user!(memberships) do
    user =
      :user
      |> Factory.create!()
      |> Ash.Changeset.for_update(:set_role, %{platform_role: :mission_user}, authorize?: false)
      |> Ash.update!()

    for project <- memberships do
      ProjectMembership.add_member!(
        %{project_id: project.id, user_id: user.id, role: :member},
        authorize?: false
      )
    end

    user
  end

  defp ticket!(%{slug: slug}, title) do
    {:ok, item} =
      Factory.create_ticket(
        %{
          number: "B-#{System.unique_integer([:positive])}",
          title: title,
          status: :open,
          project_slugs: [slug]
        },
        authorize?: false
      )

    item
  end

  defp assigns_of(view) do
    case :sys.get_state(view.pid) do
      %{socket: %{assigns: assigns}} -> assigns
      %{assigns: assigns} -> assigns
    end
  end

  test "a mission user without membership is redirected, not crashed", %{conn: conn} do
    own = project()
    other = project()
    user = mission_user!([own])

    assert {:error, {:live_redirect, %{to: "/missions", flash: %{"error" => denial}}}} =
             conn |> log_in_user(user) |> live(~p"/missions/#{other.slug}")

    assert denial =~ "You do not have access to that mission."
  end

  test "a mission user with membership still opens the workspace", %{conn: conn} do
    persisted = project()
    user = mission_user!([persisted])

    {:ok, view, _html} = conn |> log_in_user(user) |> live(~p"/missions/#{persisted.slug}")

    assert OpsCenterWeb.LiveAwait.await_html(view, :overview) =~ "Mission progress"
  end

  test "the dashboard arrives asynchronously after the shell", %{conn: conn} do
    persisted = project()
    admin = Factory.create!(:admin)
    ticket!(persisted, "Async arrival ticket")

    {:ok, view, html} = conn |> log_in_user(admin) |> live(~p"/missions/#{persisted.slug}")

    # The shell paints without blocking on the dashboard read (B-3314): the
    # initial render is the skeleton, the ticket arrives with the load.
    assert html =~ "PROGRESS"
    refute html =~ "Async arrival ticket"

    html = OpsCenterWeb.LiveAwait.await_html(view, :overview)
    assert html =~ "Async arrival ticket"
    assert html =~ "Mission progress"
  end

  test "returning from LOGS re-reads the progress dashboard", %{conn: conn} do
    persisted = project()
    admin = Factory.create!(:admin)

    ticket!(persisted, "Before the logs tab")

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/missions/#{persisted.slug}")
    OpsCenterWeb.LiveAwait.await_tab(view, :overview)

    view |> element("button[phx-value-tab=logs]") |> render_click()

    assert has_element?(view, "form[phx-change=sigint_filter]"),
           "the LOGS tab should render its filter form"

    # A ticket filed while the operator is reading logs must be visible on
    # return — this is the read the old code skipped.
    ticket!(persisted, "Filed while on logs")

    view |> element("button[phx-value-tab=overview]") |> render_click()

    assert OpsCenterWeb.LiveAwait.await_html(view, :overview) =~ "Filed while on logs"
  end

  test "a progress refresh while LOGS is showing does not crash the workspace", %{conn: conn} do
    persisted = project()
    admin = Factory.create!(:admin)

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/missions/#{persisted.slug}")
    OpsCenterWeb.LiveAwait.await_tab(view, :overview)

    view |> element("button[phx-value-tab=logs]") |> render_click()

    # The 120 s timer fires while another tab is open. It used to skip the
    # re-arm entirely; it must also keep the socket healthy.
    send(view.pid, :progress_refresh)
    assert render(view) =~ "SIGNAL"

    view |> element("button[phx-value-tab=overview]") |> render_click()
    assert OpsCenterWeb.LiveAwait.await_html(view, :overview) =~ "Mission progress"
  end

  test "an unknown broadcast does not crash the workspace", %{conn: conn} do
    persisted = project()
    admin = Factory.create!(:admin)

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/missions/#{persisted.slug}")
    OpsCenterWeb.LiveAwait.await_tab(view, :overview)

    # MissionLive subscribes to seven topics today; a new one must degrade to
    # a no-op instead of a FunctionClauseError in handle_info/2.
    send(view.pid, {:some_future_topic, %{id: "x"}})

    assert render(view) =~ "Mission progress"
  end

  test "a broadcast arriving while mission data is still loading resolves cleanly", %{conn: conn} do
    persisted = project()
    admin = Factory.create!(:admin)

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/missions/#{persisted.slug}")

    # Fleet-wide broadcast lands before the initial mission-data load returns;
    # it must not crash and the load must still land.
    send(view.pid, {:health, %{project_id: persisted.id}})
    OpsCenterWeb.LiveAwait.await_tab(view, :mission_data)

    assert render(view) =~ "Mission progress"
    assert assigns_of(view)[:mission_data_loaded]
  end

  test "a stale tab result is dropped instead of overwriting newer data", %{conn: conn} do
    persisted = project()
    admin = Factory.create!(:admin)

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/missions/#{persisted.slug}")
    OpsCenterWeb.LiveAwait.await_tab(view, :overview)

    # Simulate two traffic loads racing (rapid range flips): let both real
    # loads land, then confirm an out-of-order result from the older load
    # cannot overwrite the newer one.
    view |> element("button[phx-value-tab=traffic]") |> render_click()
    OpsCenterWeb.LiveAwait.await_tab(view, :traffic)

    view |> element(~s(button[phx-value-range="7d"])) |> render_click()
    OpsCenterWeb.LiveAwait.await_tab(view, :traffic)

    seq = get_in(assigns_of(view), [:tab_load_seq, :traffic])
    assert is_integer(seq) and seq >= 2

    # Well-shaped stand-ins: a result from the older (dropped) load pretending
    # to be a 30d report, and the newer load's own 7d report.
    stale_report = OpsCenter.Traffic.project_report(persisted, "30d")
    newer_report = OpsCenter.Traffic.project_report(persisted, "7d")

    send(view.pid, {make_ref(), {:tab_loaded, :traffic, seq - 1, {:ok, stale_report}, 100}})
    OpsCenterWeb.LiveAwait.await_tab(view, :traffic)
    assert assigns_of(view)[:traffic_report].range == "7d"

    send(view.pid, {make_ref(), {:tab_loaded, :traffic, seq, {:ok, newer_report}, 100}})
    OpsCenterWeb.LiveAwait.await_tab(view, :traffic)
    assert assigns_of(view)[:traffic_report].range == "7d"
  end

  test "slow tab loads are named in the log", %{conn: conn} do
    persisted = project()
    admin = Factory.create!(:admin)

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/missions/#{persisted.slug}")
    OpsCenterWeb.LiveAwait.await_tab(view, :overview)

    # A synthetic slow result must produce the identification warning.
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(view.pid, {make_ref(), {:tab_loaded, :traffic, 9_999, {:ok, :whatever}, 900_000}})
        OpsCenterWeb.LiveAwait.await_tab(view, :traffic)
      end)

    assert log =~ "slow tab load: traffic took 900ms"
  end

  test "the TRAFFIC tab shows a skeleton, then the report", %{conn: conn} do
    persisted = project()
    admin = Factory.create!(:admin)

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/missions/#{persisted.slug}")
    OpsCenterWeb.LiveAwait.await_tab(view, :overview)

    view |> element("button[phx-value-tab=traffic]") |> render_click()

    if assigns_of(view)[:tab_loading][:traffic] do
      assert has_element?(view, "#tab-loading-TRAFFIC")
    end

    html = OpsCenterWeb.LiveAwait.await_html(view, :traffic)
    assert has_element?(view, "#traffic-panel")
    assert html =~ "Range"
  end

  test "a traffic range change keeps the workspace alive and reloads", %{conn: conn} do
    persisted = project()
    admin = Factory.create!(:admin)

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/missions/#{persisted.slug}")
    OpsCenterWeb.LiveAwait.await_tab(view, :overview)

    view |> element("button[phx-value-tab=traffic]") |> render_click()
    OpsCenterWeb.LiveAwait.await_tab(view, :traffic)

    view |> element("button[phx-value-range=\"7d\"]") |> render_click()
    assert assigns_of(view)[:traffic_range] == "7d"

    OpsCenterWeb.LiveAwait.await_tab(view, :traffic)
    assert render(view) =~ "Range"
  end
end
