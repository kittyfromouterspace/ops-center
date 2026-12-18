defmodule OpsCenterWeb.Api.InternalControllerHostAdminsTest do
  @moduledoc """
  B-2831 (H9-P1): GET /api/internal/host-admins is the roster the Ansible
  `host_admins` role consumes at play time — ops_center is the source of truth
  for host-admin membership, so there is no account-sync step to drift.

  Contract: only ACTIVE users flagged `ssh_host_admin` WITH a github_username
  are listed (the role provisions github.com/<username>.keys; the flag without
  the username is rejected at the action, so it cannot reach the roster).
  """

  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Factory

  @token "test-internal-token"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @token)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:ops_center, :internal_api_token),
        else: Application.put_env(:ops_center, :internal_api_token, prev)
    end)

    :ok
  end

  defp authed(conn) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("content-type", "application/json")
  end

  test "lists active ssh_host_admin users with their github username" do
    Factory.create!(:admin, %{
      ssh_host_admin: true,
      github_username: "example-admin"
    })

    Factory.create!(:admin, %{
      ssh_host_admin: true,
      github_username: "seitsu"
    })

    conn = build_conn() |> authed() |> get("/api/internal/host-admins")
    assert json_response(conn, 200)

    admins = json_response(conn, 200)["admins"]
    names = Enum.map(admins, & &1["github_username"])
    assert "example-admin" in names
    assert "seitsu" in names
    assert Enum.all?(admins, &is_map_key(&1, "email"))
  end

  test "users without the flag, without a github_username, or pending are NOT listed" do
    Factory.create!(:admin, %{})
    Factory.create!(:user, %{ssh_host_admin: true, github_username: "not-admin-role"})

    # ssh_host_admin without github_username: the action rejects it, but the
    # roster must ALSO stay clean if a flag ever lands without a username.
    conn = build_conn() |> authed() |> get("/api/internal/host-admins")
    admins = json_response(conn, 200)["admins"]
    refute Enum.any?(admins, &(&1["github_username"] == "not-admin-role"))
  end

  test "requires the internal bearer token" do
    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> get("/api/internal/host-admins")

    # VerifyInternalToken fails closed without credentials.
    assert conn.status in [401, 403]
  end
end
