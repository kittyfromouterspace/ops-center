defmodule OpsCenterWeb.SettingsLiveTest do
  @moduledoc """
  System settings (B-5401): three tabs (Integrations, Access, About), each
  with something to do or to read, landing on Integrations.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.RunningVersion

  defp mint_key(owner, minter, label) do
    {:ok, key} = ApiKey.create(owner.id, %{label: label}, actor: minter)
    key
  end

  defp open(conn, path \\ "/settings") do
    {:ok, view, _html} = conn |> log_in_user_confirmed(create_admin()) |> live(path)
    view
  end

  defp tab_labels(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[role=tab]")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  describe "tabs" do
    test "are Integrations, Access and About, landing on Integrations", %{conn: conn} do
      view = open(conn)

      assert tab_labels(view) == ["Integrations", "Access", "About"]
      assert has_element?(view, "[role=tab].tab-active", "Integrations")

      # Integrations holds GitHub, the webhook and the add-ons.
      assert has_element?(view, "#settings-github")
      assert has_element?(view, "#settings-webhooks")
      assert has_element?(view, "#settings-addons")
      refute has_element?(view, "#settings-access")
      refute has_element?(view, "#settings-about")
    end

    test "the tab is part of the address", %{conn: conn} do
      view = open(conn)

      view |> element("[role=tab]", "Access") |> render_click()
      assert_patch(view, "/settings?tab=access")
      assert has_element?(view, "#settings-access")
      refute has_element?(view, "#settings-github")

      view |> element("[role=tab]", "About") |> render_click()
      assert_patch(view, "/settings?tab=about")
      assert has_element?(view, "#settings-about")
    end

    test "a link with a tab opens that tab", %{conn: conn} do
      assert conn |> open("/settings?tab=about") |> has_element?("#settings-about")
    end

    test "old tab names open the tab their content moved to", %{conn: conn} do
      conn = log_in_user_confirmed(conn, create_admin())

      for {old, section} <- [
            {"github", "#settings-github"},
            {"notifications", "#settings-webhooks"},
            {"addons", "#settings-addons"},
            {"api_keys", "#settings-access"},
            {"general", "#settings-about"},
            {"ansible", "#settings-about"}
          ] do
        {:ok, view, _} = live(conn, "/settings?tab=#{old}")
        assert has_element?(view, section), "?tab=#{old} did not show #{section}"
      end
    end

    test "an unknown tab is Integrations, from the address or from an event", %{conn: conn} do
      view = open(conn, "/settings?tab=nope")
      assert has_element?(view, "#settings-github")

      render_click(view, "change_tab", %{"tab" => "nope"})
      assert has_element?(view, "#settings-github")
    end

    test "the constants are gone: display card, Ansible path, tool count", %{conn: conn} do
      conn = log_in_user_confirmed(conn, create_admin())

      for tab <- ~w(integrations access about) do
        {:ok, view, html} = live(conn, "/settings?tab=#{tab}")

        refute html =~ "Refresh Interval"
        refute html =~ "Cyberdeck"
        refute html =~ "Infra Path"
        refute html =~ "/home/ops/infrastructure"
        refute html =~ ~r/\d+ read-only/
        # No card that copies dossier_card by hand (the component's own root
        # carries "group").
        refute has_element?(view, "main .cyber-card:not(.group)")
      end
    end
  end

  describe "Access" do
    test "lists every API key with revoke, and links to the user's own keys", %{conn: conn} do
      admin = create_admin()
      other = create_user(%{email: "collab@test.com"})
      key = mint_key(other, admin, "collab-mcp")

      {:ok, view, _html} =
        conn
        |> log_in_user_confirmed(admin)
        |> live("/settings?tab=access")

      assert has_element?(view, "#fleet-api-keys tr#fleet-key-#{key.id}", "collab@test.com")
      assert has_element?(view, "#fleet-key-#{key.id}", "collab-mcp")
      assert has_element?(view, "#fleet-key-#{key.id}", "Valid")

      # One place to make a key: Account. This tab only links there.
      assert has_element?(view, ~s(#settings-access a[href="/security?tab=api_keys"]))
      refute has_element?(view, "#personal-api-key-form")
      refute has_element?(view, "form[phx-submit='create_api_key']")
      refute render(view) =~ "mix ops_center.planning.issue_key"

      view
      |> element("#fleet-key-#{key.id} button", "Revoke")
      |> render_click()

      assert {:ok, reloaded} = Ash.get(ApiKey, key.id, actor: admin)
      assert reloaded.revoked_at
      assert has_element?(view, "#fleet-key-#{key.id}", "Revoked")
      refute has_element?(view, "#fleet-key-#{key.id} button")
      # Still on the Access tab after the action.
      assert has_element?(view, "[role=tab].tab-active", "Access")
    end
  end

  describe "About" do
    setup do
      on_exit(fn -> RunningVersion.reset_cache() end)
    end

    test "shows the running version and the MCP endpoint", %{conn: conn} do
      RunningVersion.put_cache(%{
        tag: "v9.8.7",
        commit: "0123456789abcdef",
        artifact: "fedcba987654"
      })

      view = open(conn, "/settings?tab=about")

      assert has_element?(view, "#about-release", "v9.8.7")
      assert has_element?(view, "#about-commit", "01234567")
      assert has_element?(view, "#about-build", "fedcba987654")
      assert has_element?(view, "#about-mcp-endpoint", "/mcp")
    end

    test "a development checkout says so instead of showing blanks", %{conn: conn} do
      RunningVersion.put_cache(%{tag: nil, commit: nil, artifact: nil})

      view = open(conn, "/settings?tab=about")

      assert has_element?(view, "#about-release", "Development checkout")
    end
  end
end
