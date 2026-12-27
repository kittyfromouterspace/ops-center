defmodule OpsCenter.Planning.TicketQuestionTest do
  @moduledoc """
  B-78: a comment written on the ticket page can ask a named person, and the
  question waits for them until THEY answer on the page. A comment over MCP
  carries the key owner's name, so it must not count as their answer.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Policy
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem

  setup do
    asker = Factory.create!(:admin, %{email: "asker@example.com"})
    asked = Factory.create!(:admin, %{email: "asked@example.com"})

    {:ok, item} =
      Factory.create_ticket(%{number: "B-900", title: "Second release key"},
        actor: asker
      )

    %{asker: asker, asked: asked, item: item}
  end

  defp ask(item, from, to, text \\ "Is a second key all right?") do
    BacklogItem.comment_from_page(item, %{comment: text, ask_user_id: to.id}, actor: from)
  end

  defp say(item, from, text \\ "Yes, go ahead.") do
    BacklogItem.comment_from_page(item, %{comment: text}, actor: from)
  end

  defp waiting(user), do: BacklogActivity.waiting_for_me!(actor: user)

  defp comments(item) do
    item.id
    |> BacklogActivity.for_item!(authorize?: false)
    |> Enum.filter(&(&1.action == :commented))
  end

  describe "comment_from_page" do
    test "saves the comment with its author, asking nobody", %{
      asker: asker,
      asked: asked,
      item: item
    } do
      assert {:ok, _} = say(item, asker, "Just a note")

      assert [row] = comments(item)
      assert row.summary == "Just a note"
      assert row.actor_id == asker.id
      assert row.metadata == %{"via" => "page"}
      assert waiting(asked) == []
    end

    test "refuses blank and too long text", %{asker: asker, item: item} do
      assert {:error, _} = say(item, asker, "   ")
      assert {:error, _} = say(item, asker, String.duplicate("a", 10_001))
      assert comments(item) == []
    end

    test "refuses text that looks like a secret", %{asker: asker, item: item} do
      assert {:error, error} = say(item, asker, "it is -----BEGIN RSA PRIVATE KEY-----")
      assert Exception.message(error) =~ "secret"
      assert comments(item) == []
    end

    test "is for admins only", %{asked: asked, item: item} do
      user = Factory.create!(:user, %{platform_role: :user})
      assert {:error, %Ash.Error.Forbidden{}} = ask(item, user, asked)
      assert comments(item) == []
    end

    test "fails when the comment cannot be written", %{asker: asker, item: item} do
      # Postgres refuses a NUL byte in text, so the activity insert fails.
      assert {:error, _} = say(item, asker, "a\0b")
      assert comments(item) == []
    end

    test "is not an MCP tool, so an agent cannot answer for its owner" do
      refute Enum.any?(AshAi.Info.tools(OpsCenter.Planning), &(&1.action == :comment_from_page))
      refute :comment_from_page in Policy.mcp_exposed_tools()
    end
  end

  describe "who can be asked" do
    test "only another active admin who is a person", %{asker: asker, item: item} do
      user = Factory.create!(:user, %{platform_role: :user})
      agent = Factory.create!(:admin, %{agent_principal: true})
      gone = Factory.create!(:admin)
      gone |> Ash.Changeset.for_update(:deactivate, %{}, authorize?: false) |> Ash.update!()

      for person <- [user, agent, gone, asker, %{id: Ash.UUID.generate()}] do
        assert {:error, error} = ask(item, asker, person)
        assert Exception.message(error) =~ "can't be asked"
      end

      assert comments(item) == []
    end
  end

  describe "waiting_for_me" do
    test "the question waits for the asked person and nobody else", %{
      asker: asker,
      asked: asked,
      item: item
    } do
      other = Factory.create!(:admin)
      {:ok, _} = ask(item, asker, asked)

      assert [question] = waiting(asked)
      assert question.summary == "Is a second key all right?"
      assert question.item_number == "B-900"
      assert question.item_title == "Second release key"
      assert to_string(question.actor_email) == "asker@example.com"

      assert waiting(asker) == []
      assert waiting(other) == []
    end

    test "their reply on the page clears it", %{asker: asker, asked: asked, item: item} do
      {:ok, _} = ask(item, asker, asked)
      {:ok, _} = ask(item, asker, asked, "And who holds it?")
      assert length(waiting(asked)) == 2

      {:ok, _} = say(item, asked)
      assert waiting(asked) == []
    end

    test "a comment over MCP with their key does not clear it", %{
      asker: asker,
      asked: asked,
      item: item
    } do
      {:ok, _} = ask(item, asker, asked)
      {:ok, _} = BacklogItem.comment(item, %{summary: "agent progress note"}, actor: asked)

      assert [_] = waiting(asked)
    end

    test "someone else's comment, or a reply on another ticket, does not clear it", %{
      asker: asker,
      asked: asked,
      item: item
    } do
      {:ok, other_item} =
        Factory.create_ticket(%{number: "B-901", title: "Other"}, actor: asker)

      {:ok, _} = ask(item, asker, asked)
      {:ok, _} = say(item, asker, "Any news?")
      {:ok, _} = say(other_item, asked)

      assert [_] = waiting(asked)
    end

    test "only a later reply counts, and a new question waits again", %{
      asker: asker,
      asked: asked,
      item: item
    } do
      {:ok, _} = say(item, asked, "I looked at this yesterday")
      {:ok, _} = ask(item, asker, asked)
      assert [_] = waiting(asked)

      {:ok, _} = say(item, asked)
      {:ok, _} = ask(item, asker, asked, "One more thing?")
      assert [%{summary: "One more thing?"}] = waiting(asked)
    end

    test "answering with a question back moves it to the other person", %{
      asker: asker,
      asked: asked,
      item: item
    } do
      {:ok, _} = ask(item, asker, asked)
      {:ok, _} = ask(item, asked, asker, "Whose key is it?")

      assert waiting(asked) == []
      assert [%{summary: "Whose key is it?"}] = waiting(asker)
    end
  end
end
