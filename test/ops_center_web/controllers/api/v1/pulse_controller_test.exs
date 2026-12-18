defmodule OpsCenterWeb.Api.V1.PulseControllerTest do
  @moduledoc """
  B-2319: the Pulse aggregate — infra counts computed in-process, the forge
  agent-dimension payload proxied with the caller's forwarded credential.
  Admin-only; forge-down degrades the verdict without killing it.
  """
  use OpsCenterWeb.ConnCase

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Factory

  @forge __MODULE__.ForgeStub
  @last_auth {__MODULE__, :forge_last_auth}

  setup do
    admin = Factory.create!(:admin)
    key = ApiKey.create!(admin.id, %{label: "pulse-test"}, authorize?: false)
    plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)

    Application.put_env(:ops_center, :coding_agent_token, "svc-token")

    on_exit(fn ->
      Application.delete_env(:ops_center, :coding_agent_http_opts)
      Application.delete_env(:ops_center, :coding_agent_token)
    end)

    %{
      conn: put_req_header(build_conn(), "authorization", "Bearer #{plaintext}"),
      admin_credential: plaintext
    }
  end

  defp member_conn do
    user = Factory.create!(:user)
    key = ApiKey.create!(user.id, %{label: "pulse-member"}, authorize?: false)
    plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)

    put_req_header(build_conn(), "authorization", "Bearer #{plaintext}")
  end

  defp stub_forge(payload) do
    Application.put_env(:ops_center, :coding_agent_http_opts, plug: {Req.Test, @forge})

    Req.Test.stub(@forge, fn conn ->
      record_auth(conn)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(pulse_payload()))
    end)
  end

  defp forge_down do
    Application.put_env(:ops_center, :coding_agent_http_opts, plug: {Req.Test, @forge})

    Req.Test.stub(@forge, fn conn ->
      record_auth(conn)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(500, ~s({"error":"down"}))
    end)
  end

  defp record_auth(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      [v | _] -> Process.put(@last_auth, v)
      [] -> Process.put(@last_auth, nil)
    end
  end

  defp pulse_payload do
    %{
      "ready" => true,
      "queue" => %{"available" => 1, "executing" => 2},
      "paused" => false,
      "sre_mode" => "shadow",
      "running" => [],
      "today" => %{
        "runs" => %{"succeeded" => 3, "failed" => 1, "running" => 2},
        "usage" => %{"calls" => 31, "cost_usd" => 4.12},
        "by_model" => [],
        "quota" => []
      },
      "availability" => [],
      "feed" => []
    }
  end

  test "401 without a credential" do
    assert json_response(get(build_conn(), ~p"/api/v1/pulse"), 401)
  end

  test "403 for a non-admin" do
    assert %{"error" => "the pulse is admin-only"} =
             json_response(get(member_conn(), ~p"/api/v1/pulse"), 403)
  end

  test "merges infra counts with the live forge payload", %{
    conn: conn,
    admin_credential: credential
  } do
    stub_forge(pulse_payload())

    body = json_response(get(conn, ~p"/api/v1/pulse"), 200)

    assert body["forge_available"] == true
    assert body["forge"]["queue"]["executing"] == 2
    assert body["forge"]["today"]["runs"]["succeeded"] == 3

    # An empty fleet emits nulls for the tone but the keys are always there
    # (the serializer never omits a key) — the phone renders "ALL QUIET".
    assert Map.has_key?(body["infra"], "alert_tone")
    assert is_integer(body["infra"]["drift"])
    assert is_integer(body["infra"]["down"])

    # Identity is FORWARDED, scheme-stripped: the forge saw the raw
    # credential.
    assert Process.get(@last_auth) == "Bearer svc-token"
    refute Process.get(@last_auth) =~ credential
  end

  test "the forge being down keeps the verdict alive with infra only", %{conn: conn} do
    forge_down()

    body = json_response(get(conn, ~p"/api/v1/pulse"), 200)

    assert body["forge_available"] == false
    assert body["forge"] == nil
    assert Map.has_key?(body["infra"], "alert_tone")
    assert is_integer(body["infra"]["drift"])
    assert is_integer(body["infra"]["down"])
  end
end
