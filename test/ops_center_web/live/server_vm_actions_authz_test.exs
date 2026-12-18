defmodule OpsCenterWeb.ServerVmActionsAuthzTest do
  @moduledoc """
  B-4847: ServerLive/VmLive operator buttons run as the signed-in user, and the
  dead `/api/vms/*` routes are gone.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Server
  alias OpsCenter.Factory

  test "an admin can drain and bring a server online from ServerLive", %{conn: conn} do
    admin = Factory.create!(:user, %{platform_role: :admin})
    server = Factory.create!(:server, %{})
    {:ok, view, _} = conn |> log_in_user(admin) |> live(~p"/servers/#{server.id}")

    render_click(view, "drain", %{})
    assert Ash.get!(Server, server.id, authorize?: false).status == :draining

    render_click(view, "bring_online", %{})
    assert Ash.get!(Server, server.id, authorize?: false).status == :online
  end

  test "a non-admin cannot drain a server from ServerLive", %{conn: conn} do
    user = Factory.create!(:user, %{platform_role: :mission_user})
    server = Factory.create!(:server, %{})

    case conn |> log_in_user(user) |> live(~p"/servers/#{server.id}") do
      {:ok, view, _} ->
        render_click(view, "drain", %{})
        refute Ash.get!(Server, server.id, authorize?: false).status == :draining

      {:error, _redirect} ->
        :ok
    end
  end

  test "host security is fleet-operator only", %{conn: conn} do
    user = Factory.create!(:user, %{platform_role: :mission_user})

    assert {:error, {_, %{to: "/missions"}}} =
             conn |> log_in_user(user) |> live(~p"/host-security")
  end

  test "an unauthenticated /projects/:id redirect does not reveal the slug", %{conn: conn} do
    project = Factory.create!(:project, %{slug: "hidden-#{System.unique_integer([:positive])}"})
    conn = get(conn, ~p"/projects/#{project.id}")
    refute (conn |> get_resp_header("location") |> List.first() || "") =~ project.slug
  end

  test "the legacy /api/vms routes are not routable" do
    for {verb, path} <- [
          {"POST", "/api/vms/x/start"},
          {"POST", "/api/vms/x/stop"},
          {"POST", "/api/vms/x/restart"},
          {"GET", "/api/vms/x/logs"}
        ] do
      assert Phoenix.Router.route_info(OpsCenterWeb.Router, verb, path, "localhost") == :error
    end
  end
end
