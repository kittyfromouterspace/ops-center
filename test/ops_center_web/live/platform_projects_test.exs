defmodule OpsCenterWeb.PlatformProjectsTest do
  @moduledoc "B-5043: OpsCenter's own projects are a separate, admin-only section."
  use OpsCenterWeb.ConnCase

  import ExUnit.CaptureIO
  import Phoenix.LiveViewTest

  alias OpsCenter.ControlPlane.HostAgents
  alias OpsCenter.Factory
  alias OpsCenter.Release.Bootstrap

  setup do
    capture_io(fn -> {:ok, _} = Bootstrap.register_platform(version: "v1.1.1") end)
    :ok
  end

  test "an admin sees the Platform section", %{conn: conn} do
    {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions")

    for slug <- ~w(ops_center build_agent fusebox) do
      assert has_element?(view, ~s(#platform-projects a[href="/missions/#{slug}"]))
      refute has_element?(view, ~s(#mission-groups a[href="/missions/#{slug}"]))
    end
  end

  test "a user neither sees the section nor can open a system project", %{conn: conn} do
    conn = log_in_user(conn, Factory.create!(:user))
    {:ok, view, html} = live(conn, ~p"/missions")

    refute has_element?(view, "#platform-projects")
    refute html =~ "/missions/ops_center"
    assert {:error, {kind, _}} = live(conn, ~p"/missions/ops_center")
    assert kind in [:redirect, :live_redirect]
  end

  test "an admin can bind a secret to OpsCenter", %{conn: conn} do
    {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/secrets")

    view |> element("button", "CONTAINER BINDINGS") |> render_click()
    html = view |> element("#platform-targets button", "ops_center") |> render_click()

    assert html =~ "This is part of OpsCenter itself"
    assert has_element?(view, "button[phx-click=new_binding]")
  end

  test "the host agent's page shows the agent on each server", %{conn: conn} do
    capture_io(fn ->
      {:ok, _} = Bootstrap.register_server("server1", ip_address: "192.0.2.11")
      {:ok, _} = Bootstrap.register_server("voter", ip_address: "192.0.2.13", host_type: :vm)
    end)

    previous = Application.get_env(:ops_center, HostAgents)
    probe = fn _node -> {:ok, %{version: "1.1.1", uptime_s: 7200}} end
    Application.put_env(:ops_center, HostAgents, probe: probe)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ops_center, HostAgents, previous),
        else: Application.delete_env(:ops_center, HostAgents)
    end)

    {:ok, view, _html} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions/fusebox")

    view |> element("button[phx-value-tab=replicas]") |> render_click()
    html = render_async(view)

    assert has_element?(view, "#host-agents tr", "server1")
    refute has_element?(view, "#host-agents tr", "voter")
    assert html =~ "1.1.1"
    refute html =~ "No servers are chosen for this mission"
  end

  test "a system project's page has no delete button", %{conn: conn} do
    {:ok, view, _html} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/missions/ops_center")

    view |> element("button[phx-value-tab=settings]") |> render_click()
    html = render_async(view)
    assert html =~ "Operators"
    refute html =~ "delete_mission"
  end
end
