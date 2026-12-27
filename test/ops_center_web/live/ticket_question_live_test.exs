defmodule OpsCenterWeb.TicketQuestionLiveTest do
  @moduledoc "B-78: ask a named person on a ticket, and see what is waiting for you."
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem

  setup do
    asker = Factory.create!(:admin, %{email: "asker@example.com"})
    asked = Factory.create!(:admin, %{email: "asked@example.com"})

    {:ok, item} =
      BacklogItem.create(%{number: "B-900", title: "Second release key"}, actor: asker)

    %{asker: asker, asked: asked, item: item}
  end

  defp open(user, path), do: build_conn() |> log_in_user(user) |> live(path)

  test "asking on the ticket page puts the question on the other person's list", %{
    asker: asker,
    asked: asked
  } do
    {:ok, view, _} = open(asker, ~p"/backlog/B-900")

    view
    |> form("#ticket-comment-form",
      comment: %{text: "Is a second key all right?", ask_user_id: asked.id}
    )
    |> render_submit()

    assert has_element?(view, "#ticket-activity", "Is a second key all right?")
    assert has_element?(view, "#ticket-activity", "asked asked@example.com")
    # The field is empty again.
    refute view |> element("#ticket-comment-form textarea") |> render() =~ "second key"

    {:ok, list, _} = open(asked, ~p"/backlog")
    assert has_element?(list, "#waiting-for-you a[href='/backlog/B-900#ticket-comment']")
    assert has_element?(list, "#waiting-for-you", "Is a second key all right?")
    assert has_element?(list, "#waiting-for-you", "asker@example.com")

    {:ok, own, _} = open(asker, ~p"/backlog")
    refute has_element?(own, "#waiting-for-you")
  end

  test "Mission Control counts the questions, and a reply clears them", %{
    asker: asker,
    asked: asked,
    item: item
  } do
    {:ok, _} =
      BacklogItem.comment_from_page(item, %{comment: "All right?", ask_user_id: asked.id}, actor: asker)

    {:ok, home, _} = open(asked, ~p"/")
    assert has_element?(home, "#needs-you-questions[href='/backlog#waiting-for-you']", "1")

    {:ok, view, _} = open(asked, ~p"/backlog/B-900")
    view |> form("#ticket-comment-form", comment: %{text: "Yes"}) |> render_submit()

    {:ok, home, _} = open(asked, ~p"/")
    assert has_element?(home, "#needs-you-questions", "0")
    assert BacklogActivity.waiting_for_me!(actor: asked) == []
  end

  test "a refused comment keeps the text and says why", %{asker: asker} do
    {:ok, view, _} = open(asker, ~p"/backlog/B-900")

    view
    |> form("#ticket-comment-form", comment: %{text: "it is -----BEGIN RSA PRIVATE KEY-----"})
    |> render_submit()

    assert view |> element("#ticket-comment-form textarea") |> render() =~ "BEGIN RSA"
    assert has_element?(view, "#ticket-comment-error", "secret")

    # Correcting the text takes the old error away.
    view |> form("#ticket-comment-form", comment: %{text: "Fixed"}) |> render_change()
    refute has_element?(view, "#ticket-comment-error")
  end

  test "the Ask list offers the other active admins only", %{asker: asker, asked: asked} do
    Factory.create!(:user, %{email: "reader@example.com"})
    Factory.create!(:admin, %{email: "bot@example.com", agent_principal: true})

    {:ok, view, _} = open(asker, ~p"/backlog/B-900")
    select = view |> element("#ticket-comment-form select") |> render()

    assert select =~ to_string(asked.email)
    refute select =~ "asker@example.com"
    refute select =~ "reader@example.com"
    refute select =~ "bot@example.com"
  end

  test "someone who may only read tickets gets no comment form" do
    prev = Application.get_env(:ops_center, :user_role_scope)
    Application.put_env(:ops_center, :user_role_scope, :fleet)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :user_role_scope, prev),
        else: Application.delete_env(:ops_center, :user_role_scope)
    end)

    user = Factory.create!(:user, %{platform_role: :user})
    {:ok, view, _} = open(user, ~p"/backlog/B-900")

    refute has_element?(view, "#ticket-comment-form")
    render_hook(view, "comment", %{"comment" => %{"text" => "hello"}})
    refute has_element?(view, "#ticket-activity", "hello")
  end
end
