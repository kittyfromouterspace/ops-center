defmodule OpsCenterWeb.McpMemoryE2ETest do
  @moduledoc """
  End-to-end through the real MCP server (B-244/B-245 project memory): a
  *user-role* API key (not admin) calls `remember_memory` over `POST /mcp`, the
  memory lands in Recollect scoped to the project, and `search_memory` is
  reachable with the same key. This proves the "reuse user keys" decision at the
  door — unlike the admin-only planning writes — across auth → router → tool →
  policy → generic action → facade.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Ecto.Query

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Factory
  alias OpsCenter.Repo
  alias Recollect.Schema.Entry

  # B-4846: these keys act fleet-wide (the single-team model). The tenant
  # boundary itself is covered by OpsCenter.TenantIsolationTest.
  setup do
    prev = Application.get_env(:ops_center, :user_role_scope)
    Application.put_env(:ops_center, :user_role_scope, :fleet)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :user_role_scope, prev),
        else: Application.delete_env(:ops_center, :user_role_scope)
    end)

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

  test "a user-role key writes and reads project memory over MCP", %{conn: conn} do
    admin = Factory.create!(:admin)
    user = Factory.create!(:user, %{platform_role: :user})
    key = api_key_for(user, admin)
    project = Factory.create!(:project, %{slug: "memtest-#{System.unique_integer([:positive])}"})

    write_conn =
      mcp_call(conn, key, "remember_memory", %{
        "input" => %{
          "project" => project.slug,
          "content" => "The fc-bridge IP is a pure function of the server ordinal.",
          "agent" => "claude_code"
        }
      })

    assert write_conn.status == 200
    payload = Jason.decode!(write_conn.resp_body)

    refute get_in(payload, ["result", "isError"]) == true,
           "MCP tool returned an error: #{inspect(payload)}"

    # The memory landed, scoped to the project.
    entry =
      Repo.one(
        from(e in Entry,
          where: e.scope_id == ^project.id and ilike(e.content, "%fc-bridge IP is a pure function%")
        )
      )

    assert entry
    assert entry.metadata["project"] == project.slug
    assert entry.metadata["author"] == to_string(user.email)

    # Search is reachable with the same user key (retrieval ranking covered by
    # the facade unit tests; here we only assert the door is open).
    read_conn =
      mcp_call(conn, key, "search_memory", %{
        "input" => %{"project" => project.slug, "query" => "fc-bridge"}
      })

    assert read_conn.status == 200
    read_payload = Jason.decode!(read_conn.resp_body)
    refute get_in(read_payload, ["result", "isError"]) == true
  end

  test "a user-role key stages a raw note over MCP (bulk-import path)", %{conn: conn} do
    admin = Factory.create!(:admin)
    user = Factory.create!(:user, %{platform_role: :user})
    key = api_key_for(user, admin)
    project = Factory.create!(:project, %{slug: "memtest-#{System.unique_integer([:positive])}"})

    conn =
      mcp_call(conn, key, "stage_memory", %{
        "input" => %{
          "project" => project.slug,
          "content" => "raw harvested note about the bulletin parser",
          "agent" => "claude_code",
          "node_id" => "tester@laptop"
        }
      })

    assert conn.status == 200
    refute get_in(Jason.decode!(conn.resp_body), ["result", "isError"]) == true

    {:ok, staged} = OpsCenter.Agent.MemoryStaging.for_project(project.slug, authorize?: false)
    assert [row] = staged
    assert row.content =~ "bulletin parser"
    assert row.metadata["node_id"] == "tester@laptop"
  end
end
