defmodule OpsCenterWeb.Plugs.VerifyInternalTokenTest do
  @moduledoc """
  Two properties of the internal-API bearer check:

  * Rotation without a half-written state. Hosts read the shared bearer from
    their deploy secrets, guests from their env, so they cannot switch in the
    same second. While `INTERNAL_API_TOKEN_PREVIOUS` is set, the plug accepts
    it alongside the current value; unset, it stops working.
  * The audit line names the real peer. A rejected request is logged with the
    caller's address; that must be `conn.remote_ip` (resolved by RemoteIp in
    the endpoint), never the first `X-Forwarded-For` entry, which the client
    writes itself.
  """
  # Mutates application env read by every internal-API request.
  use OpsCenterWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.ControlPlane.CapabilityGrants
  alias OpsCenter.Factory
  alias OpsCenterWeb.Plugs.VerifyInternalToken

  @current "current-shared-value-for-test"
  @previous "previous-shared-value-for-test"

  setup do
    saved =
      for k <- [:internal_api_token, :internal_api_token_previous],
          do: {k, Application.fetch_env(:ops_center, k)}

    Application.put_env(:ops_center, :internal_api_token, @current)

    on_exit(fn ->
      for {k, v} <- saved do
        case v do
          {:ok, val} -> Application.put_env(:ops_center, k, val)
          :error -> Application.delete_env(:ops_center, k)
        end
      end
    end)
  end

  defp call(token, conn \\ build_conn()) do
    conn
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
    |> VerifyInternalToken.call([])
  end

  describe "rotation" do
    test "the current value is accepted" do
      refute call(@current).halted
    end

    test "the previous value is accepted while it is configured" do
      Application.put_env(:ops_center, :internal_api_token_previous, @previous)
      refute call(@previous).halted
      refute call(@current).halted
    end

    test "the previous value is refused once it is unset" do
      Application.delete_env(:ops_center, :internal_api_token_previous)
      conn = call(@previous)
      assert conn.halted
      assert conn.status == 401
    end

    test "an empty previous value accepts nothing extra" do
      Application.put_env(:ops_center, :internal_api_token_previous, "")
      assert call("").halted
    end
  end

  describe "audit address" do
    test "a rejected request is logged with the peer address, not a forged X-Forwarded-For" do
      conn =
        Plug.Conn.put_req_header(
          %{build_conn() | remote_ip: {192, 0, 2, 10}},
          "x-forwarded-for",
          "203.0.113.99"
        )

      log = capture_log(fn -> call("not-a-valid-bearer", conn) end)

      assert log =~ "ip=192.0.2.10"
      refute log =~ "203.0.113.99"
    end
  end

  describe "B-39: retiring the shared bearer" do
    setup do
      saved = Application.fetch_env(:ops_center, :internal_api_shared_bearer)
      VerifyInternalToken.reset_shared_bearer_log()

      on_exit(fn ->
        case saved do
          {:ok, v} -> Application.put_env(:ops_center, :internal_api_shared_bearer, v)
          :error -> Application.delete_env(:ops_center, :internal_api_shared_bearer)
        end
      end)
    end

    defp shared(conn, path) do
      conn
      |> put_req_header("authorization", "Bearer #{@current}")
      |> put_req_header("content-type", "application/json")
      |> post(path, %{"events" => []})
    end

    test "each shared-bearer use is logged once per route, caller and hour", %{conn: conn} do
      log =
        capture_log(fn ->
          shared(conn, "/api/internal/security/events")
          shared(build_conn(), "/api/internal/security/events")
        end)

      assert [_one] = Regex.scan(~r/internal shared bearer used route=/, log)
      assert log =~ "security/events"
      refute log =~ @current
    end

    test "refuse turns the shared bearer away; a grant still works", %{conn: conn} do
      Application.put_env(:ops_center, :internal_api_shared_bearer, "refuse")

      assert shared(conn, "/api/internal/security/events").status == 401

      Factory.create!(:server, %{name: "vit-host"})
      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      {:ok, _} =
        CapabilityGrants.register_host_observation(
          "vit-host",
          CapabilityGrants.hash_token(token)
        )

      resp =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/internal/security/events", %{"events" => []})

      assert resp.status == 200
    end
  end
end
