defmodule OpsCenterWeb.McpToolCallAuditTest do
  @moduledoc """
  B-800: every MCP tool call is recorded.

  The bug being closed is subtle enough to be worth restating: JSON-RPC returns
  tool errors inside an **HTTP 200**, so the Phoenix request log could not tell
  a working call from a rejected one, and `ash_ai` emits no telemetry at all.
  These assert on both halves — that calls are recorded, and that a failure is
  recorded AS a failure despite the 200.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.McpToolCall
  alias OpsCenter.Factory

  # B-5431: a new ticket names a mission.
  setup do
    Factory.create!(:project, %{slug: "fixture-m"})
    :ok
  end

  defp api_key_for(user, minter) do
    {:ok, key} = ApiKey.create(user.id, %{label: "test"}, actor: minter)
    key.__metadata__.plaintext_api_key
  end

  defp mcp_call(conn, key, tool, args) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => tool, "arguments" => args}
      })

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer #{key}")
    |> post("/mcp", body)
  end

  # The plug records in a detached task after the response is sent, so give it
  # a moment. Poll rather than sleep a fixed time.
  defp await_calls(expected_count, tries \\ 50) do
    {:ok, rows} = McpToolCall.recent(%{}, authorize?: false)

    cond do
      length(rows) >= expected_count -> rows
      tries == 0 -> rows
      true -> Process.sleep(20) && await_calls(expected_count, tries - 1)
    end
  end

  setup do
    admin = Factory.create!(:admin, %{email: "auditor@example.org"})
    %{admin: admin, key: api_key_for(admin, admin)}
  end

  test "a successful call is recorded with its actor, size and argument shape", %{
    conn: conn,
    admin: admin,
    key: key
  } do
    assert %{status: 200} =
             mcp_call(conn, key, "create_backlog_item", %{
               "input" => %{"project_slugs" => ["fixture-m"], "title" => "recorded"}
             })

    assert [call] = await_calls(1)

    assert call.tool_name == "create_backlog_item"
    assert call.outcome == :ok
    assert is_nil(call.error_class)
    assert call.actor_id == admin.id
    assert call.actor_email == "auditor@example.org"
    assert call.result_bytes > 0
    assert is_integer(call.duration_ms)

    # Argument SHAPE, not values — the title itself must not be stored.
    assert call.argument_keys == ["input.project_slugs", "input.title"]
  end

  test "a FAILED call is recorded as an error despite the HTTP 200", %{conn: conn, key: key} do
    # Missing required argument: JSON-RPC answers 200 with isError inside.
    assert %{status: 200} = mcp_call(conn, key, "get_backlog_item", %{"input" => %{}})

    assert [call] = await_calls(1)

    assert call.tool_name == "get_backlog_item"
    assert call.outcome == :error
    assert call.error_class == :invalid_argument
    assert call.error_message =~ "required"
  end

  test "a permission failure is recorded — it arrives as a PROTOCOL error, not isError", %{
    conn: conn
  } do
    admin = Factory.create!(:admin)
    user = Factory.create!(:user, %{platform_role: :user})
    user_key = api_key_for(user, admin)

    mcp_call(conn, user_key, "create_backlog_item", %{
      "input" => %{"project_slugs" => ["fixture-m"], "title" => "nope"}
    })

    assert [call] = await_calls(1)
    assert call.outcome == :error

    # ash_ai resolves the tool against what the actor may use, so a non-admin
    # key calling an admin tool is told `Tool not found` at the JSON-RPC
    # protocol level — a permission failure wearing a misleading message, and
    # in a different response shape from a tool-level error. Recording it
    # faithfully is what makes the pattern visible: not_found on a tool that
    # plainly exists means permissions, not a typo.
    assert call.error_class == :not_found
    assert call.error_message =~ "Tool not found"
  end

  test "protocol chatter is not recorded — only tools/call", %{conn: conn, key: key} do
    body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer #{key}")
    |> post("/mcp", body)

    Process.sleep(100)
    assert {:ok, []} = McpToolCall.recent(%{}, authorize?: false)
  end

  describe "usage aggregation" do
    test "counts calls and errors per tool", %{conn: conn, key: key} do
      mcp_call(conn, key, "create_backlog_item", %{
        "input" => %{"project_slugs" => ["fixture-m"], "title" => "one"}
      })

      mcp_call(conn, key, "create_backlog_item", %{
        "input" => %{"project_slugs" => ["fixture-m"], "title" => "two"}
      })

      mcp_call(conn, key, "get_backlog_item", %{"input" => %{}})

      await_calls(3)

      {:ok, usage} =
        McpToolCall
        |> Ash.ActionInput.for_action(:usage, %{}, authorize?: false)
        |> Ash.run_action()

      by_tool = Map.new(usage, &{&1["tool"], &1})

      assert by_tool["create_backlog_item"]["calls"] == 2
      assert by_tool["create_backlog_item"]["errors"] == 0
      assert by_tool["get_backlog_item"]["errors"] == 1
      assert "invalid_argument" in by_tool["get_backlog_item"]["error_classes"]
      assert by_tool["create_backlog_item"]["median_result_bytes"] > 0
    end
  end
end
