defmodule OpsCenterWeb.SecurityApiKeysTest do
  @moduledoc """
  The personal API-key management surface (/security → API Keys tab) and the
  `last_used_at` stamping that backs fleet key status.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Accounts.ApiKey

  defp mint_key(owner, minter, label \\ "test-key") do
    {:ok, key} = ApiKey.create(owner.id, %{label: label}, actor: minter)
    key
  end

  describe "personal API-key tab" do
    test "users generate and revoke their own keys", %{conn: conn} do
      user = create_user()

      {:ok, view, _html} =
        conn
        |> log_in_user_confirmed(user)
        |> live("/security")

      view |> element("button", "API KEYS") |> render_click()

      assert has_element?(view, "#personal-api-key-form")

      view
      |> element("#personal-api-key-form")
      |> render_submit(%{"label" => "Claude Desktop"})

      assert has_element?(view, "#new-api-key")
      assert render(view) =~ "Claude Desktop"

      {:ok, [key]} = ApiKey.list(actor: user)

      view
      |> element("#personal-api-key-#{key.id} button", "Revoke")
      |> render_click()

      assert {:ok, reloaded} = Ash.get(ApiKey, key.id, actor: user)
      assert reloaded.revoked_at

      # B-5400: revoked keys are hidden behind a toggle.
      refute has_element?(view, "#personal-api-key-#{key.id}")
      view |> element("#toggle-revoked-keys") |> render_click()
      assert render(view) =~ "REVOKED"
    end

    test "users only see their own keys", %{conn: conn} do
      admin = create_admin()
      user = create_user()
      other = create_user(%{email: "other-api@test.com"})

      _own_key = mint_key(user, admin, "my-mcp")
      _other_key = mint_key(other, admin, "other-mcp")

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live("/security")

      view |> element("button", "API KEYS") |> render_click()

      html = render(view)
      assert html =~ "my-mcp"
      refute html =~ "other-mcp"
    end
  end

  describe "fleet API-key tab" do
    test "security does not expose fleet keys", %{conn: conn} do
      admin = create_admin()

      {:ok, view, _html} =
        conn
        |> log_in_user(admin)
        |> live("/security")

      assert has_element?(view, "button", "API KEYS")
      refute has_element?(view, "button", "FLEET KEYS")
      refute render(view) =~ "Every API key issued across the fleet"
    end
  end

  describe "last_used_at stamping" do
    test "an MCP request stamps the key's last_used_at", %{conn: conn} do
      admin = create_admin()
      key = mint_key(admin, admin)
      assert is_nil(key.last_used_at)

      plaintext = key.__metadata__.plaintext_api_key

      body =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "list_backlog", "arguments" => %{}}
        })

      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer #{plaintext}")
      |> post("/mcp", body)

      # Stamping is a detached best-effort Task — poll briefly for it to land.
      assert eventually(fn ->
               case Ash.get(ApiKey, key.id, authorize?: false) do
                 {:ok, %{last_used_at: %DateTime{}}} -> true
                 _ -> false
               end
             end)
    end

    test "touch_last_used sets the timestamp", %{conn: _conn} do
      admin = create_admin()
      key = mint_key(admin, admin)

      {:ok, touched} = ApiKey.touch_last_used(key, authorize?: false)
      assert %DateTime{} = touched.last_used_at
    end
  end

  defp eventually(fun, retries \\ 50) do
    cond do
      fun.() ->
        true

      retries <= 0 ->
        false

      true ->
        Process.sleep(20)
        eventually(fun, retries - 1)
    end
  end
end
