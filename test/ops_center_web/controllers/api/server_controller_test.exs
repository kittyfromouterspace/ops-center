defmodule OpsCenterWeb.Api.ServerControllerTest do
  @moduledoc """
  B-1458 (API-01): the server-operation routes must actually work for admins
  and refuse non-admins — previously both endpoints passed a map into a
  positional-arg code interface (so the routes 422'd forever) and admitted
  :user against an admin-only policy.
  """
  use OpsCenterWeb.ConnCase

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.Server
  alias OpsCenter.Factory

  defp api_key_conn(conn, user) do
    key = ApiKey.create!(user.id, %{label: "test"}, authorize?: false)
    plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)
    put_req_header(conn, "authorization", "Bearer #{plaintext}")
  end

  test "an admin can drain a valid server", %{conn: conn} do
    admin = Factory.create!(:admin)
    server = Factory.create!(:server)

    conn =
      conn
      |> api_key_conn(admin)
      |> post(~p"/api/servers/#{server.id}/drain")

    assert %{"status" => "draining"} = json_response(conn, 200)
    assert Server.get!(server.id, authorize?: false).status == :draining
  end

  test "an admin can bring a drained server back online", %{conn: conn} do
    admin = Factory.create!(:admin)
    server = Factory.create!(:server, %{status: :draining})

    conn =
      conn
      |> api_key_conn(admin)
      |> post(~p"/api/servers/#{server.id}/bring-online")

    assert %{"status" => "online"} = json_response(conn, 200)
    assert Server.get!(server.id, authorize?: false).status == :online
  end

  test "a non-admin (:user) key receives 403 on both commands", %{conn: conn} do
    user = Factory.create!(:user)
    server = Factory.create!(:server)

    conn = conn |> api_key_conn(user) |> post(~p"/api/servers/#{server.id}/drain")
    assert json_response(conn, 403)

    conn = build_conn() |> api_key_conn(user) |> post(~p"/api/servers/#{server.id}/bring-online")
    assert json_response(conn, 403)
  end

  test "draining a nonexistent server returns 422", %{conn: conn} do
    admin = Factory.create!(:admin)
    missing = Ecto.UUID.generate()

    conn =
      conn
      |> api_key_conn(admin)
      |> post(~p"/api/servers/#{missing}/drain")

    assert json_response(conn, 422)
  end
end
