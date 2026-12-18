defmodule OpsCenterWeb.NotificationPreferencesLiveTest do
  @moduledoc "B-2317: any signed-in user can set their own push preferences."
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.NotificationPreference
  alias OpsCenter.Factory

  test "a user saves their default row", %{conn: conn} do
    user = Factory.create!(:user)
    conn = log_in_user(conn, user)

    {:ok, view, html} = live(conn, ~p"/notifications")
    assert html =~ "Default (all my projects)"

    view
    |> form("#pref-default", %{"min_tier" => "page", "categories" => ["availability"]})
    |> render_submit()

    assert [%{project_id: nil, min_tier: :page, categories: [:availability]}] =
             Ash.read!(NotificationPreference, actor: user)
  end
end
