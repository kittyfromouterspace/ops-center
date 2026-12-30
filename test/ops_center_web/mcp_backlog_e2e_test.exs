defmodule OpsCenterWeb.McpBacklogE2ETest do
  @moduledoc """
  End-to-end through the real MCP server (B-291 + B-294): an admin API key calls
  `create_backlog_item` over `POST /mcp`, the write lands, and the after-action
  enqueues a memory sync that ingests it into Recollect. This exercises the full
  external chain a collaborator/agent hits — auth → router → tool → policy →
  action → after_action — not just the resource layer.
  """
  use OpsCenterWeb.ConnCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  import Ecto.Query

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.BacklogMemoryWorker
  alias OpsCenter.Repo
  alias Recollect.Schema.Document

  # Only admins can mint API keys, so issue them with an admin actor (as the
  # operator would when provisioning a collaborator).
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

  test "admin creates a backlog item over MCP and it ingests into memory", %{conn: conn} do
    admin = Factory.create!(:admin)
    key = api_key_for(admin, admin)

    # AshAi nests create/update inputs under "input".
    conn =
      mcp_call(conn, key, "create_backlog_item", %{
        "input" => %{
          "project_slugs" => ["fixture-m"],
          "number" => "B-330",
          "title" => "Filed via MCP",
          "body" => "created through the MCP server end to end"
        }
      })

    assert conn.status == 200
    payload = Jason.decode!(conn.resp_body)

    refute get_in(payload, ["result", "isError"]) == true,
           "MCP tool returned an error: #{inspect(payload)}"

    # The write landed.
    assert {:ok, item} = BacklogItem.by_number("B-330", authorize?: false)
    assert item.title == "Filed via MCP"

    # The after-action enqueued a memory sync; running it ingests the row.
    assert_enqueued(worker: BacklogMemoryWorker, args: %{backlog_item_id: item.id})
    assert :ok = BacklogMemoryWorker.perform(%Oban.Job{args: %{"backlog_item_id" => item.id}})

    doc =
      Repo.one(from(d in Document, where: d.source_id == ^BacklogMemoryWorker.source_id("B-330")))

    assert doc
    assert doc.title =~ "B-330"
  end

  # B-799. The bug this closes was not "the data is missing" — the comment rows
  # were always there. It was that nothing serialized them out, so a caller who
  # only has MCP could write notes and never read anyone else's. Asserting the
  # tool's `load` config is not enough to prove that: a loaded-but-private field
  # is dropped silently by the serializer. This asserts the wire payload.
  defp tool_result(conn) do
    payload = Jason.decode!(conn.resp_body)

    refute get_in(payload, ["result", "isError"]) == true,
           "MCP tool returned an error: #{inspect(payload)}"

    payload
    |> get_in(["result", "content"])
    |> List.wrap()
    |> Enum.map_join(& &1["text"])
    |> Jason.decode!()
  end

  test "comments written over MCP can be read back over MCP, with their author", %{conn: conn} do
    author = Factory.create!(:admin, %{email: "tobi@example.com"})
    key = api_key_for(author, author)

    assert %{status: 200} =
             mcp_call(conn, key, "create_backlog_item", %{
               "input" => %{
                 "project_slugs" => ["fixture-m"],
                 "number" => "B-799",
                 "title" => "Read comments back"
               }
             })

    # B-804: the write tools address a ticket by its B-NNN, like everything
    # else on the surface. Before that they took the UUID, so appending a note
    # cost a prior get_backlog_item purely to learn the id.
    assert %{status: 200} =
             conn
             |> mcp_call(key, "comment_backlog", %{
               "number" => "B-799",
               "input" => %{"summary" => "the premise here is wrong"}
             })
             |> tap(&refute(get_in(Jason.decode!(&1.resp_body), ["result", "isError"]) == true))

    # 1. The dedicated trail tool names who said what. (Read-action arguments
    #    arrive nested under "input", same as create/update.)
    trail =
      conn
      |> mcp_call(key, "backlog_activity", %{"input" => %{"number" => "B-799"}})
      |> tool_result()

    note = Enum.find(List.wrap(trail), &(&1["action"] == "commented"))
    assert note["summary"] == "the premise here is wrong"
    assert note["actor_email"] == "tobi@example.com"
    assert note["inserted_at"], "a comment with no date is half a comment"

    # 2. And the ordinary single-ticket lookup carries it, so reading a ticket
    #    and reading its discussion is one call, not two.
    [item] =
      conn
      |> mcp_call(key, "get_backlog_item", %{"input" => %{"number" => "B-799"}})
      |> tool_result()
      |> List.wrap()

    assert item["comment_count"] == 1

    assert [%{"summary" => "the premise here is wrong", "actor_email" => "tobi@example.com"}] =
             item["comments"]
  end

  # B-802. The observed failure was agents filing with a number they had worked
  # out from `list_backlog` — which is leverage-sorted and capped, so the real
  # maximum is usually not in it. Now they do not have to know it at all.
  test "a ticket can be filed over MCP with no number, and the server returns the one it assigned",
       %{conn: conn} do
    admin = Factory.create!(:admin)
    key = api_key_for(admin, admin)

    {:ok, _} =
      Factory.create_ticket(%{number: "B-870", title: "the current maximum"},
        authorize?: false
      )

    filed =
      conn
      |> mcp_call(key, "create_backlog_item", %{
        "input" => %{
          "project_slugs" => ["fixture-m"],
          "title" => "filed without guessing a number"
        }
      })
      |> tool_result()

    assert filed["number"] == "B-871"
    assert filed["title"] == "filed without guessing a number"

    # And it is a real ticket, not just a response.
    assert {:ok, item} = BacklogItem.by_number("B-871", authorize?: false)
    assert item.title == "filed without guessing a number"
  end

  test "a user-role key is refused the write over MCP (role gate holds at the door)", %{
    conn: conn
  } do
    admin = Factory.create!(:admin)
    user = Factory.create!(:user, %{platform_role: :user})
    key = api_key_for(user, admin)

    mcp_call(conn, key, "create_backlog_item", %{
      "input" => %{"project_slugs" => ["fixture-m"], "number" => "B-331", "title" => "nope"}
    })

    # Either the tool reports an error, or the request is rejected — but the row
    # must not exist either way.
    assert {:error, _} = BacklogItem.by_number("B-331", authorize?: false)
  end
end
