defmodule OpsCenterWeb.Api.ProjectNodeStatusControllerTest do
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Domain.ProjectNodeStatus

  @path "/api/internal/project_node_status"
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

  test "rejects without bearer token", %{conn: conn} do
    assert json_response(post(conn, @path, %{}), 401)
  end

  test "400 when node is missing", %{conn: conn} do
    conn = conn |> authed() |> post(@path, %{"status" => %{}})
    assert json_response(conn, 400)["error"] =~ "node"
  end

  test "200 + upserts the node status with parsed fields", %{conn: conn} do
    node = "project-node-#{System.unique_integer([:positive])}"

    body = %{
      "node" => node,
      "project_slug" => "example_app",
      "status" => %{
        "needs_login" => true,
        "last_success_at" => "2026-06-27T15:33:49Z",
        "last_run_at" => "2026-06-27T17:58:40Z",
        "last_error" => "backfill stopped at issue 1744 (rc=1) — likely login needed",
        "consecutive_failures" => 6
      }
    }

    conn = conn |> authed() |> post(@path, body)
    assert json_response(conn, 200) == %{"status" => "ok"}

    row = latest(node)
    assert row.project_slug == "example_app"
    assert row.needs_login == true
    assert row.consecutive_failures == 6
    assert row.last_success_at == ~U[2026-06-27 15:33:49Z]
    assert row.last_error =~ "login needed"
    assert %DateTime{} = row.reported_at
    assert row.raw["needs_login"] == true
  end

  test "upsert keeps one row per node (latest wins)", %{conn: conn} do
    node = "project-node-#{System.unique_integer([:positive])}"
    base = %{"node" => node, "project_slug" => "example_app"}

    conn
    |> authed()
    |> post(@path, Map.put(base, "status", %{"needs_login" => true, "consecutive_failures" => 6}))

    conn
    |> authed()
    |> post(
      @path,
      Map.put(base, "status", %{"needs_login" => false, "consecutive_failures" => 0})
    )

    rows = Enum.filter(ProjectNodeStatus.list!(authorize?: false), &(&1.node == node))
    assert length(rows) == 1
    assert hd(rows).needs_login == false
    assert hd(rows).consecutive_failures == 0
  end

  defp latest(node) do
    [authorize?: false] |> ProjectNodeStatus.list!() |> Enum.find(&(&1.node == node))
  end
end
