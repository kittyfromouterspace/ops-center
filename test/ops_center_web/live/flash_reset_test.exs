defmodule OpsCenterWeb.FlashResetTest do
  @moduledoc """
  B-5396: a flash stayed until it was clicked away, so the page went on
  showing the result of an earlier action (and an old error sat on top of a
  new success). The next action a person takes removes the old message;
  typing in a form does not.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Factory
  alias OpsCenterWeb.FlashReset

  test "the next action removes the previous message", %{conn: conn} do
    server = Factory.create!(:server, %{status: :online})

    {:ok, view, _} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/servers/#{server.id}")

    view |> element("#server-drain") |> render_click()
    assert has_element?(view, "#flash-info")

    render_click(view, "change_tab", %{"tab" => "metrics"})
    refute has_element?(view, "#flash-info")
  end

  test "an action's own message is shown", %{conn: conn} do
    server = Factory.create!(:server, %{status: :online})

    {:ok, view, _} =
      conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/servers/#{server.id}")

    view |> element("#server-drain") |> render_click()
    view |> element("#server-bring-online") |> render_click()

    assert has_element?(view, "#flash-info", "is online")
  end

  test "typing in a form (a change event) keeps the message" do
    refute FlashReset.clears?("search", %{"_target" => ["query"], "query" => "a"})
    assert FlashReset.clears?("save", %{"query" => "a"})
    assert FlashReset.clears?("drain", %{})
  end
end
