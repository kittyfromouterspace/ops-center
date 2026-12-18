defmodule OpsCenterWeb.Api.V1.PushDevicesControllerTest do
  @moduledoc """
  B-160: the `/api/v1/push-devices` surface — idempotent registration with the
  cross-account claim refusal, self-scoped listing, and anti-enumerable
  deletion (someone else's device id reads as 404, not 403).
  """
  use OpsCenterWeb.ConnCase

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.PushDevice
  alias OpsCenter.Factory

  defp key_conn(conn, user) do
    key = ApiKey.create!(user.id, %{label: "push-devices-test"}, authorize?: false)
    plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)
    put_req_header(conn, "authorization", "Bearer #{plaintext}")
  end

  defp token(n), do: "ExponentPushToken[controller-#{n}]"

  defp device_count, do: length(Ash.read!(PushDevice, authorize?: false))

  test "401 without a bearer token", %{conn: conn} do
    assert json_response(get(conn, ~p"/api/v1/push-devices"), 401)
  end

  test "posts without auth are 401 too", %{conn: conn} do
    conn =
      post(conn, ~p"/api/v1/push-devices", %{"expo_push_token" => token(0)})

    assert json_response(conn, 401)
  end

  test "registers a device for the caller", %{conn: conn} do
    user = Factory.create!(:user)

    body =
      conn
      |> key_conn(user)
      |> post(~p"/api/v1/push-devices", %{
        "expo_push_token" => token(1),
        "platform" => "android",
        "label" => "operator phone"
      })
      |> json_response(200)

    assert body["id"]
    assert body["platform"] == "android"
    assert body["label"] == "operator phone"
    assert body["expo_push_token"] == token(1)
    assert body["last_seen_at"]
    assert body["revoked_at"] == nil

    [row] = Ash.read!(PushDevice, authorize?: false)
    assert row.user_id == user.id
    assert row.platform == :android
  end

  test "registration is an idempotent upsert — second call refreshes, not duplicates", %{
    conn: conn
  } do
    user = Factory.create!(:user)
    conn = key_conn(conn, user)

    first =
      conn
      |> post(~p"/api/v1/push-devices", %{
        "expo_push_token" => token(2),
        "platform" => "android",
        "label" => "old"
      })
      |> json_response(200)

    second =
      conn
      |> post(~p"/api/v1/push-devices", %{
        "expo_push_token" => token(2),
        "platform" => "ios",
        "label" => "same install"
      })
      |> json_response(200)

    assert device_count() == 1
    assert second["id"] == first["id"]
    assert second["platform"] == "ios"
    assert second["label"] == "same install"
  end

  test "a token claimed by another account is refused, leaving their row intact", %{conn: conn} do
    alice = Factory.create!(:user)
    bob = Factory.create!(:user)

    conn
    |> key_conn(alice)
    |> post(~p"/api/v1/push-devices", %{"expo_push_token" => token(3), "label" => "alice's"})
    |> json_response(200)

    conn = key_conn(conn, bob)

    body =
      conn
      |> post(~p"/api/v1/push-devices", %{"expo_push_token" => token(3), "label" => "bob's"})
      |> json_response(422)

    assert body["error"] == "failed to update push devices"

    [row] = Ash.read!(PushDevice, authorize?: false)
    assert row.user_id == alice.id
    assert row.label == "alice's"
  end

  test "a registration without expo_push_token is 422", %{conn: conn} do
    user = Factory.create!(:user)

    body =
      conn
      |> key_conn(user)
      |> post(~p"/api/v1/push-devices", %{"platform" => "android"})
      |> json_response(422)

    assert body["error"] == "expo_push_token is required"
    assert device_count() == 0
  end

  test "listing is self-scoped: you only ever see your own devices", %{conn: conn} do
    alice = Factory.create!(:user)
    bob = Factory.create!(:user)

    conn
    |> key_conn(alice)
    |> post(~p"/api/v1/push-devices", %{"expo_push_token" => token(4)})
    |> json_response(200)

    conn
    |> key_conn(bob)
    |> post(~p"/api/v1/push-devices", %{"expo_push_token" => token(5)})
    |> json_response(200)

    body = json_response(get(key_conn(conn, alice), ~p"/api/v1/push-devices"), 200)

    assert length(body["data"]) == 1
    assert [%{"expo_push_token" => alice_token}] = body["data"]
    assert alice_token == token(4)
  end

  test "deleting your own device removes it", %{conn: conn} do
    user = Factory.create!(:user)
    conn = key_conn(conn, user)

    device =
      conn
      |> post(~p"/api/v1/push-devices", %{"expo_push_token" => token(6)})
      |> json_response(200)

    assert "" == conn |> delete(~p"/api/v1/push-devices/#{device["id"]}") |> response(204)
    assert device_count() == 0
  end

  test "deleting someone else's device reads as 404 and leaves the row", %{conn: conn} do
    alice = Factory.create!(:user)
    bob = Factory.create!(:user)
    conn = key_conn(conn, alice)

    device =
      conn
      |> post(~p"/api/v1/push-devices", %{"expo_push_token" => token(7)})
      |> json_response(200)

    conn = key_conn(conn, bob)

    body =
      conn
      |> delete(~p"/api/v1/push-devices/#{device["id"]}")
      |> json_response(404)

    assert body["error"] == "push device not found"
    assert device_count() == 1
  end

  test "a DELETE id that isn't a UUID reads as 404", %{conn: conn} do
    user = Factory.create!(:user)

    body =
      conn
      |> key_conn(user)
      |> delete(~p"/api/v1/push-devices/not-a-uuid")
      |> json_response(404)

    assert body["error"] == "push device not found"
  end
end
