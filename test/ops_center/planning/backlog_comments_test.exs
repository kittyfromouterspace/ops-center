defmodule OpsCenter.Planning.BacklogCommentsTest do
  @moduledoc """
  B-799: `comment_backlog` was a write-only surface — notes went in and no MCP
  tool read them back. These lock the read side: the trail is addressable by
  B-NNN, it names its author, and a single-ticket lookup carries the notes.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Policy
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem

  setup do
    author = OpsCenter.Factory.create!(:admin, %{email: "tobi@example.com"})

    {:ok, item} =
      OpsCenter.Factory.create_ticket(
        %{number: "B-799", title: "Read comments back", impact: 4, complexity: 2},
        actor: author
      )

    {:ok, _} = BacklogItem.comment(item, %{summary: "premise looks wrong to me"}, actor: author)
    {:ok, _} = BacklogItem.comment(item, %{summary: "second thought: it isn't"}, actor: author)

    %{author: author, item: item}
  end

  describe "for_number/2 (the backlog_activity tool action)" do
    test "reads a ticket's trail by its human key, newest first", %{author: author} do
      {:ok, rows} = BacklogActivity.for_number("B-799", actor: author)

      assert Enum.map(rows, & &1.summary) == [
               "second thought: it isn't",
               "premise looks wrong to me",
               nil
             ]

      assert Enum.map(rows, & &1.action) == [:commented, :commented, :filed]
    end

    test "the action facet narrows to one verb", %{author: author} do
      {:ok, rows} = BacklogActivity.for_number("B-799", %{action: :commented}, actor: author)
      assert length(rows) == 2
      assert Enum.all?(rows, &(&1.action == :commented))
    end

    test "names the author, not just an opaque actor_id", %{author: author} do
      {:ok, [row | _]} = BacklogActivity.for_number("B-799", actor: author)
      assert to_string(row.actor_email) == "tobi@example.com"
    end

    test "attribution survives a reader who may not read the User row", %{
      author: author,
      item: item
    } do
      # A mission_user may read only ITSELF (User policy), so an authorized
      # aggregate would blank the author out based on who is asking. It must not.
      # B-5423: the reader is a member of the ticket's mission, or it would not
      # read the trail at all.
      project = OpsCenter.Factory.create!(:project, %{slug: "comments-mission"})
      reader = OpsCenter.Factory.create!(:user, %{platform_role: :mission_user})

      OpsCenter.Domain.ProjectMembership.add_member!(
        %{project_id: project.id, user_id: reader.id, role: :member},
        authorize?: false
      )

      {:ok, _} = BacklogItem.update(item, %{project_slugs: [project.slug]}, actor: author)

      {:ok, [row | _]} = BacklogActivity.for_number("B-799", actor: reader)
      assert to_string(row.actor_email) == to_string(author.email)
    end

    test "an unknown ticket number is an empty trail, not an error", %{author: author} do
      assert {:ok, []} = BacklogActivity.for_number("B-99999", actor: author)
    end
  end

  describe "get_backlog_item carries the discussion" do
    test "comments are loaded with their author", %{author: author, item: item} do
      {:ok, loaded} = BacklogItem.by_number(item.number, actor: author)

      assert Enum.map(loaded.comments, & &1.summary) == [
               "second thought: it isn't",
               "premise looks wrong to me"
             ]

      assert Enum.all?(loaded.comments, &(to_string(&1.actor_email) == "tobi@example.com"))
      assert loaded.comment_count == 2
    end

    test "the ship narrative counts as a note; claim churn does not", %{
      author: author,
      item: item
    } do
      {:ok, _} =
        OpsCenter.Planning.BacklogClaim
        |> Ash.ActionInput.for_action(
          :claim,
          %{number: "B-799", agent: "claude_code", host: "laptop"},
          actor: author
        )
        |> Ash.run_action()

      {:ok, _} = BacklogItem.ship(item, %{summary: "shipped as X"}, actor: author)

      {:ok, loaded} = BacklogItem.by_number("B-799", actor: author)
      verbs = Enum.map(loaded.comments, & &1.action)

      assert :shipped in verbs
      refute :claimed in verbs
      assert loaded.comment_count == 3
    end

    test "a listing carries comment_count so a queue scan shows where discussion is", %{
      author: author
    } do
      {:ok, rows} = BacklogItem.active(actor: author)
      row = Enum.find(rows, &(&1.number == "B-799"))
      assert row.comment_count == 2
    end
  end

  describe "MCP exposure" do
    test "backlog_activity is a read-only observation tool" do
      assert :backlog_activity in Policy.read_only_mcp_tools()
      assert Policy.classify_mcp_tool(:backlog_activity) == :observe
      assert Policy.mcp_tool_allowed?(:backlog_activity)
      assert :backlog_activity in Policy.mcp_exposed_tools()
    end

    test "the tool loads actor_email — a private aggregate is loaded but never serialized" do
      tool = Enum.find(AshAi.Info.tools(OpsCenter.Planning), &(&1.name == :backlog_activity))

      assert tool.resource == BacklogActivity
      assert tool.action == :for_number
      assert :actor_email in List.wrap(tool.load)
    end

    test "get_backlog_item loads comments with their author" do
      tool = Enum.find(AshAi.Info.tools(OpsCenter.Planning), &(&1.name == :get_backlog_item))
      assert Keyword.get(List.wrap(tool.load), :comments) == [:actor_email]
      assert :comment_count in List.wrap(tool.load)
    end
  end
end
