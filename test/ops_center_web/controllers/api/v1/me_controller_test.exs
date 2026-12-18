defmodule OpsCenterWeb.Api.V1.MeControllerTest do
  @moduledoc """
  B-476: `GET /api/v1/me` returns the authenticated caller's identity + project
  access (slug/name/role), the federation primitive consumed by fleet tools
  (the agent harness). Self-scoped — the caller's own context only.
  """
  use OpsCenterWeb.ConnCase

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory

  defp key_conn(conn, user) do
    key = ApiKey.create!(user.id, %{label: "test"}, authorize?: false)
    plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)
    put_req_header(conn, "authorization", "Bearer #{plaintext}")
  end

  defp add_membership(user, project, role) do
    ProjectMembership
    |> Ash.Changeset.for_create(
      :create,
      %{project_id: project.id, user_id: user.id, role: role},
      authorize?: false
    )
    |> Ash.create!()
  end

  defp set_role!(user, role) do
    user
    |> Ash.Changeset.for_update(:set_role, %{platform_role: role}, authorize?: false)
    |> Ash.update!()
  end

  test "401 without a bearer token", %{conn: conn} do
    assert json_response(get(conn, ~p"/api/v1/me"), 401)
  end

  test "returns the caller's identity with no memberships", %{conn: conn} do
    admin = Factory.create!(:admin)

    body = json_response(get(key_conn(conn, admin), ~p"/api/v1/me"), 200)

    assert body["email"] == to_string(admin.email)
    assert body["platform_role"] == "admin"
    assert body["status"] == "active"
    assert body["projects"] == []
  end

  test "lists the caller's project memberships as slug/name/role", %{conn: conn} do
    user = Factory.create!(:user)
    alpha = Factory.create!(:project, slug: "alpha", name: "Alpha")
    beta = Factory.create!(:project, slug: "beta", name: "Beta")
    add_membership(user, alpha, :owner)
    add_membership(user, beta, :viewer)

    body = json_response(get(key_conn(conn, user), ~p"/api/v1/me"), 200)

    assert body["platform_role"] == "user"

    assert Enum.sort_by(body["projects"], & &1["slug"]) == [
             %{"slug" => "alpha", "name" => "Alpha", "role" => "owner"},
             %{"slug" => "beta", "name" => "Beta", "role" => "viewer"}
           ]
  end

  test "a mission_user sees only their own memberships", %{conn: conn} do
    mission = :user |> Factory.create!() |> set_role!(:mission_user)
    other = Factory.create!(:user)

    gamma = Factory.create!(:project, slug: "gamma", name: "Gamma")
    add_membership(mission, gamma, :member)
    add_membership(other, Factory.create!(:project, slug: "delta"), :owner)

    body = json_response(get(key_conn(conn, mission), ~p"/api/v1/me"), 200)

    assert body["platform_role"] == "mission_user"
    assert [%{"slug" => "gamma", "name" => "Gamma", "role" => "member"}] = body["projects"]
  end
end
