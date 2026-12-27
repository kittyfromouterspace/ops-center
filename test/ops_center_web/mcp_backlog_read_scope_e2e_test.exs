defmodule OpsCenterWeb.McpBacklogReadScopeE2ETest do
  @moduledoc """
  B-5423 through the real MCP server: a mission user's API key cannot list,
  search, fetch, or read the activity or claims of a ticket of a mission they
  are not in. Before the fix every one of these returned the whole backlog.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogClaim
  alias OpsCenter.Planning.BacklogItem

  setup do
    admin = Factory.create!(:admin, %{email: "owner@example.org"})
    member = Factory.create!(:user, %{platform_role: :mission_user, email: "member@example.org"})

    mine = Factory.create!(:project, %{slug: "scope-mine"})
    other = Factory.create!(:project, %{slug: "scope-other"})

    ProjectMembership.add_member!(%{project_id: mine.id, user_id: member.id, role: :member},
      authorize?: false
    )

    for {number, title, slugs, status} <- [
          {"B-9001", "mine open scopeword", [mine.slug], :open},
          {"B-9002", "other open scopeword", [other.slug], :open},
          {"B-9003", "unlinked open scopeword", [], :open},
          {"B-9004", "other shipped scopeword", [other.slug], :shipped},
          {"B-9005", "other soaking scopeword", [other.slug], :soak},
          {"B-9006", "mine shipped scopeword", [mine.slug], :shipped}
        ] do
      {:ok, item} =
        Factory.create_ticket(
          %{number: number, title: title, status: status, project_slugs: slugs},
          actor: admin
        )

      {:ok, _} = BacklogItem.comment(item, %{summary: "internal note on #{number}"}, actor: admin)

      if status == :open do
        for host <- ["host-a", "host-b"] do
          {:ok, _} =
            BacklogClaim
            |> Ash.ActionInput.for_action(
              :claim,
              %{number: number, agent: "claude_code", host: host},
              actor: admin
            )
            |> Ash.run_action()
        end
      end
    end

    {:ok, key} = ApiKey.create(member.id, %{label: "test"}, actor: admin)
    {:ok, admin_key} = ApiKey.create(admin.id, %{label: "test"}, actor: admin)

    %{
      key: key.__metadata__.plaintext_api_key,
      admin_key: admin_key.__metadata__.plaintext_api_key
    }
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

  defp text(conn) do
    conn.resp_body
    |> Jason.decode!()
    |> get_in(["result", "content"])
    |> List.wrap()
    |> Enum.map_join(& &1["text"])
  end

  defp error?(conn) do
    payload = Jason.decode!(conn.resp_body)
    get_in(payload, ["result", "isError"]) == true or Map.has_key?(payload, "error")
  end

  defp result(conn) do
    refute error?(conn), "MCP tool returned an error: #{conn.resp_body}"
    conn |> text() |> Jason.decode!()
  end

  defp row_numbers(page), do: Enum.map(page["rows"], & &1["number"])

  @hidden ["B-9002", "B-9004", "B-9005"]

  defp refute_hidden(numbers) do
    for number <- @hidden do
      refute number in numbers, "#{number} leaked: #{inspect(numbers)}"
    end
  end

  test "list_backlog and backlog_history show only the member's mission", %{conn: conn, key: key} do
    page = conn |> mcp_call(key, "list_backlog", %{"input" => %{"limit" => 200}}) |> result()
    assert Enum.sort(row_numbers(page)) == ["B-9001", "B-9003"]
    refute_hidden(row_numbers(page))
    assert page["total"] == 2

    page = conn |> mcp_call(key, "backlog_history", %{"input" => %{"limit" => 200}}) |> result()
    assert row_numbers(page) == ["B-9006"]
  end

  test "search_backlog finds nothing outside the member's mission", %{conn: conn, key: key} do
    page =
      conn |> mcp_call(key, "search_backlog", %{"input" => %{"query" => "scopeword"}}) |> result()

    assert Enum.sort(row_numbers(page)) == ["B-9001", "B-9003", "B-9006"]
    assert page["total"] == 3

    page =
      conn |> mcp_call(key, "search_backlog", %{"input" => %{"query" => "B-9002"}}) |> result()

    assert page["rows"] == []

    page =
      conn
      |> mcp_call(key, "search_backlog", %{"input" => %{"project" => "scope-other"}})
      |> result()

    assert page["rows"] == []
  end

  test "get_backlog_item returns an own ticket and not the others", %{conn: conn, key: key} do
    [item] =
      conn
      |> mcp_call(key, "get_backlog_item", %{"input" => %{"number" => "B-9001"}})
      |> result()
      |> List.wrap()

    assert item["title"] == "mine open scopeword"

    for number <- @hidden do
      response = mcp_call(conn, key, "get_backlog_item", %{"input" => %{"number" => number}})
      refute text(response) =~ "scopeword", "#{number} leaked: #{response.resp_body}"
      refute response.resp_body =~ "internal note"
    end
  end

  test "backlog_activity returns no trail for another mission's ticket", %{conn: conn, key: key} do
    trail =
      conn |> mcp_call(key, "backlog_activity", %{"input" => %{"number" => "B-9001"}}) |> result()

    assert Enum.any?(List.wrap(trail), &(&1["summary"] == "internal note on B-9001"))

    for number <- @hidden do
      response = mcp_call(conn, key, "backlog_activity", %{"input" => %{"number" => number}})
      refute response.resp_body =~ "internal note", "#{number} trail leaked"
      refute response.resp_body =~ "owner@example.org"
    end
  end

  test "list_backlog_claims, list_forked_backlog and list_soaking are scoped", %{
    conn: conn,
    key: key
  } do
    claims =
      conn |> mcp_call(key, "list_backlog_claims", %{"input" => %{}}) |> result() |> List.wrap()

    assert claims |> Enum.map(& &1["item_number"]) |> Enum.uniq() |> Enum.sort() == [
             "B-9001",
             "B-9003"
           ]

    claims =
      conn
      |> mcp_call(key, "list_backlog_claims", %{"input" => %{"number" => "B-9002"}})
      |> result()
      |> List.wrap()

    assert claims == []

    page = conn |> mcp_call(key, "list_forked_backlog", %{"input" => %{}}) |> result()
    assert Enum.sort(row_numbers(page)) == ["B-9001", "B-9003"]

    page = conn |> mcp_call(key, "list_soaking", %{"input" => %{}}) |> result()
    assert page["rows"] == []
  end

  test "claim_backlog_item does not reveal a ticket the caller cannot read", %{
    conn: conn,
    key: key
  } do
    for number <- ["B-9002"] do
      response =
        mcp_call(conn, key, "claim_backlog_item", %{
          "input" => %{"number" => number, "agent" => "codex", "host" => "laptop"}
        })

      assert error?(response)
      refute response.resp_body =~ "scopeword"
      refute response.resp_body =~ "owner@example.org"
    end

    response =
      mcp_call(conn, key, "mark_backlog_implemented", %{
        "input" => %{"number" => "B-9002", "agent" => "codex", "host" => "laptop"}
      })

    assert error?(response)
    assert {:ok, %{status: :open}} = BacklogItem.by_number("B-9002", authorize?: false)
  end

  test "an admin key still sees every ticket", %{conn: conn, admin_key: admin_key} do
    page =
      conn
      |> mcp_call(admin_key, "search_backlog", %{"input" => %{"query" => "scopeword"}})
      |> result()

    assert page["total"] == 6

    trail =
      conn
      |> mcp_call(admin_key, "backlog_activity", %{"input" => %{"number" => "B-9003"}})
      |> result()

    assert Enum.any?(List.wrap(trail), &(&1["summary"] == "internal note on B-9003"))
  end
end
