defmodule OpsCenterWeb.Api.V1.NotificationPreferencesControllerTest do
  @moduledoc """
  B-2317: `/api/v1/notification-preferences` — self-scoped, idempotent per
  (caller, project).
  """
  use OpsCenterWeb.ConnCase

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Factory

  defp key_conn(conn, user) do
    key = ApiKey.create!(user.id, %{label: "prefs-test"}, authorize?: false)

    put_req_header(
      conn,
      "authorization",
      "Bearer #{Ash.Resource.get_metadata(key, :plaintext_api_key)}"
    )
  end

  setup %{conn: conn} do
    user = Factory.create!(:user)
    project = Factory.create!(:project)

    # B-4846: a :user reaches the projects it is a member of.
    OpsCenter.Domain.ProjectMembership.add_member!(
      %{project_id: project.id, user_id: user.id, role: :member},
      authorize?: false
    )

    %{conn: key_conn(conn, user), user: user, project: project}
  end

  test "lists nothing at first, with the valid categories and tiers", %{conn: conn} do
    body = conn |> get(~p"/api/v1/notification-preferences") |> json_response(200)
    assert body["data"] == []
    assert "dependencies" in body["categories"]
    assert body["tiers"] == ["page", "notify", "off"]
  end

  test "PUT is an idempotent upsert per project", %{conn: conn, project: project} do
    put(conn, ~p"/api/v1/notification-preferences", %{
      "project" => project.slug,
      "min_tier" => "page"
    })

    body =
      conn
      |> put(~p"/api/v1/notification-preferences", %{
        "project" => project.slug,
        "min_tier" => "notify",
        "categories" => ["availability"],
        "include_affected" => true
      })
      |> json_response(200)

    assert body["project"] == project.slug
    assert body["min_tier"] == "notify"
    assert body["categories"] == ["availability"]
    assert body["include_affected"] == true

    assert [_one] =
             conn
             |> get(~p"/api/v1/notification-preferences")
             |> json_response(200)
             |> Map.get("data")
  end

  test "the default row has no project, and there is only one", %{conn: conn} do
    put(conn, ~p"/api/v1/notification-preferences", %{"min_tier" => "off"})

    body =
      conn
      |> put(~p"/api/v1/notification-preferences", %{"min_tier" => "page"})
      |> json_response(200)

    assert body["project"] == nil

    assert [%{"min_tier" => "page"}] =
             conn
             |> get(~p"/api/v1/notification-preferences")
             |> json_response(200)
             |> Map.get("data")
  end

  test "bad input is 422", %{conn: conn} do
    assert json_response(
             put(conn, ~p"/api/v1/notification-preferences", %{"min_tier" => "loud"}),
             422
           )

    assert json_response(
             put(conn, ~p"/api/v1/notification-preferences", %{"categories" => ["nope"]}),
             422
           )

    assert json_response(
             put(conn, ~p"/api/v1/notification-preferences", %{"project" => "no-such-project"}),
             422
           )
  end

  test "someone else's row is 404 on delete", %{conn: conn} do
    other = Factory.create!(:user)
    other_conn = key_conn(build_conn(), other)

    row =
      other_conn
      |> put(~p"/api/v1/notification-preferences", %{"min_tier" => "off"})
      |> json_response(200)

    assert json_response(delete(conn, ~p"/api/v1/notification-preferences/#{row["id"]}"), 404)
    assert response(delete(other_conn, ~p"/api/v1/notification-preferences/#{row["id"]}"), 204)
  end
end
