defmodule OpsCenterWeb.Api.VictoriaLogsSelectPasswordControllerTest do
  @moduledoc """
  B-5113: POST /api/internal/victorialogs/select-password is how Ansible hands
  the vault's select password to ops center. Shared internal bearer only; the
  value is never echoed.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.ControlPlane.CapabilityGrants

  @token "test-internal-token"
  @path "/api/internal/victorialogs/select-password"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @token)
    prev_verify = Application.get_env(:ops_center, :victorialogs_select_password_verify)

    Application.put_env(:ops_center, :victorialogs_select_password_verify, fn pw ->
      if pw == "store-accepts-this-0123", do: :ok, else: {:error, :rejected}
    end)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :internal_api_token, prev),
        else: Application.delete_env(:ops_center, :internal_api_token)

      if prev_verify,
        do: Application.put_env(:ops_center, :victorialogs_select_password_verify, prev_verify),
        else: Application.delete_env(:ops_center, :victorialogs_select_password_verify)
    end)

    :ok
  end

  defp post_pw(conn, bearer, password) do
    conn
    |> put_req_header("authorization", "Bearer #{bearer}")
    |> put_req_header("content-type", "application/json")
    |> post(@path, Jason.encode!(%{password: password}))
  end

  test "stores a password the store accepts, then reports unchanged; never echoes it", %{
    conn: conn
  } do
    resp = post_pw(conn, @token, "store-accepts-this-0123")
    assert %{"result" => "stored"} = json_response(resp, 200)
    refute resp.resp_body =~ "store-accepts-this-0123"

    assert %{"result" => "unchanged"} =
             build_conn() |> post_pw(@token, "store-accepts-this-0123") |> json_response(200)
  end

  test "a password the store rejects is 422 and not stored", %{conn: conn} do
    resp = post_pw(conn, @token, "not-the-store-password")
    assert %{"error" => "rejected_by_store"} = json_response(resp, 422)
    refute resp.resp_body =~ "not-the-store-password"
  end

  test "a capability grant (a VM's credential) is refused", %{conn: conn} do
    {:ok, _grant, token} =
      CapabilityGrants.issue(:runtime_heartbeat,
        subject: "app@server1",
        slug: "app",
        server_name: "server1",
        capabilities: [:heartbeat_write]
      )

    resp = post_pw(conn, token, "store-accepts-this-0123")
    assert resp.status in [401, 403]
  end

  # GrantRouteScope already refuses a grant on this route; the controller
  # refuses it again, so a later route-scope change cannot open it.
  test "the controller itself refuses a request carrying a grant", %{conn: conn} do
    resp =
      conn
      |> Plug.Conn.assign(:internal_grant, %{id: "g"})
      |> Phoenix.Controller.put_format("json")
      |> OpsCenterWeb.Api.VictoriaLogsController.select_password(%{
        "password" => "store-accepts-this-0123"
      })

    assert resp.status == 403
  end

  test "no bearer is refused", %{conn: conn} do
    resp =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(@path, Jason.encode!(%{password: "store-accepts-this-0123"}))

    assert resp.status == 401
  end
end
