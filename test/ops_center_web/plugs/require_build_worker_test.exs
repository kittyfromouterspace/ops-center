defmodule OpsCenterWeb.Plugs.RequireBuildWorkerTest do
  @moduledoc """
  B-1452: build-queue and artifact-registration endpoints accept the build
  worker's grant; the shared bearer every tenant VM holds is accepted only
  while BUILD_API_SHARED_BEARER=allow, and never once it is `refuse`.
  """
  use OpsCenterWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.ControlPlane.CapabilityGrants

  @token "test-internal-token"

  setup do
    prev_token = Application.get_env(:ops_center, :internal_api_token)
    prev_mode = Application.get_env(:ops_center, :build_api_shared_bearer)
    Application.put_env(:ops_center, :internal_api_token, @token)

    on_exit(fn ->
      restore(:internal_api_token, prev_token)
      restore(:build_api_shared_bearer, prev_mode)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:ops_center, key)
  defp restore(key, value), do: Application.put_env(:ops_center, key, value)

  defp grant(type, caps) do
    {:ok, _grant, token} =
      CapabilityGrants.issue(type,
        subject: "build_agent/build_worker",
        slug: "build_agent",
        capabilities: caps
      )

    token
  end

  defp bearer(conn, token) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
  end

  # An empty queue answers 204, so a claim is a side-effect-free auth probe.
  defp claim(conn, token), do: conn |> bearer(token) |> post("/api/internal/build-queue/claim", %{})

  test "with no configured switch the shared bearer is refused (B-4841 secure default)", %{
    conn: conn
  } do
    Application.delete_env(:ops_center, :build_api_shared_bearer)

    log = capture_log(fn -> assert claim(conn, @token).status == 403 end)
    assert log =~ "shared-bearer"
  end

  test "the build_worker grant is accepted", %{conn: conn} do
    Application.put_env(:ops_center, :build_api_shared_bearer, :refuse)
    assert claim(conn, grant(:build_worker, [:build_write])).status == 204
  end

  test "the shared bearer is accepted while the switch is :allow", %{conn: conn} do
    Application.put_env(:ops_center, :build_api_shared_bearer, :allow)
    assert claim(conn, @token).status == 204
  end

  test "the shared bearer is refused once the switch is :refuse", %{conn: conn} do
    Application.put_env(:ops_center, :build_api_shared_bearer, :refuse)

    log =
      capture_log(fn ->
        assert %{"error" => "forbidden"} = conn |> claim(@token) |> json_response(403)
      end)

    assert log =~ "shared-bearer"
    refute log =~ @token
  end

  test "artifact registration is refused to the shared bearer under :refuse", %{conn: conn} do
    Application.put_env(:ops_center, :build_api_shared_bearer, :refuse)

    capture_log(fn ->
      conn =
        conn
        |> bearer(@token)
        |> post("/api/internal/artifacts", %{"project_slug" => "x", "artifact_hash" => "deadbeef"})

      assert json_response(conn, 403)
    end)
  end

  test "another grant type is refused even under :allow", %{conn: conn} do
    Application.put_env(:ops_center, :build_api_shared_bearer, :allow)

    capture_log(fn ->
      token = grant(:gate_runner, [:record_step_timings, :build_write])
      assert conn |> claim(token) |> json_response(403)
    end)
  end

  test "a build_worker grant without :build_write is refused", %{conn: conn} do
    capture_log(fn ->
      assert conn |> claim(grant(:build_worker, [:something])) |> json_response(403)
    end)
  end

  test "the fusebox inventory report is not gated by this plug", %{conn: conn} do
    Application.put_env(:ops_center, :build_api_shared_bearer, :refuse)

    conn =
      conn
      |> bearer(@token)
      |> post("/api/internal/artifacts/inventory", %{"host" => "server4", "artifacts" => []})

    refute conn.status == 403
  end
end
