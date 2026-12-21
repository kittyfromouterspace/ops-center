defmodule OpsCenterWeb.SettingsLiveTest do
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Accounts.ApiKey

  defp mint_key(owner, minter, label) do
    {:ok, key} = ApiKey.create(owner.id, %{label: label}, actor: minter)
    key
  end

  test "API key tab shows system status and fleet keys without personal key controls", %{
    conn: conn
  } do
    admin = create_admin()
    other = create_user(%{email: "collab@test.com"})
    key = mint_key(other, admin, "collab-mcp")

    {:ok, view, _html} =
      conn
      |> log_in_user_confirmed(admin)
      |> live("/settings")

    view
    |> element("button", "API KEY STATUS")
    |> render_click()

    assert has_element?(view, "button", "API KEY STATUS")
    html = render(view)
    assert html =~ "System API Keys"
    assert html =~ "collab@test.com"
    assert html =~ "collab-mcp"
    assert html =~ "VALID"
    refute html =~ "mix ops_center.planning.issue_key"
    refute has_element?(view, "#personal-api-key-form")
    refute has_element?(view, "form[phx-submit='create_api_key']")

    view
    |> element("button[phx-value-id='#{key.id}']", "REVOKE")
    |> render_click()

    assert {:ok, reloaded} = Ash.get(ApiKey, key.id, actor: admin)
    assert reloaded.revoked_at
    assert render(view) =~ "REVOKED"
  end
end
