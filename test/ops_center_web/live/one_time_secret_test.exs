defmodule OpsCenterWeb.OneTimeSecretTest do
  @moduledoc """
  B-5400: a new API key and the backup codes are shown once. The card they
  are shown in can copy and download them, and is dismissed only with an
  explicit "I have stored it".
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Accounts.ApiKey

  defp open(conn, user) do
    {:ok, view, _html} = conn |> log_in_user_confirmed(user) |> live("/security")
    view
  end

  defp api_keys_tab(view) do
    view |> element("button", "API KEYS") |> render_click()
    view
  end

  defp create_key(view, label) do
    view |> element("#personal-api-key-form") |> render_submit(%{"label" => label})
  end

  defp text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.trim()
  end

  describe "a new API key" do
    test "is shown in the card with a working copy button and no download", %{conn: conn} do
      view = conn |> open(create_user()) |> api_keys_tab()
      create_key(view, "Claude Desktop")

      card = "#new-api-key"
      assert has_element?(view, "#{card}[phx-hook]")
      assert text(view, "#{card}-value [data-secret]") =~ ~r/\A\S{20,}\z/
      assert has_element?(view, "#{card}-copy[data-copy]")
      assert has_element?(view, "#{card}-status[role='status']")
      refute has_element?(view, "#{card}-download")

      # The old button dispatched an event nothing listened to.
      refute render(view) =~ "phx:copy"
    end

    test "stays until the user says it is stored", %{conn: conn} do
      view = conn |> open(create_user()) |> api_keys_tab()
      create_key(view, "CI")
      key = text(view, "#new-api-key-value [data-secret]")

      assert has_element?(
               view,
               "#new-api-key-form input[type='checkbox'][name='stored'][required]"
             )

      # A dismiss without the acknowledgement, as a script or an old page would send it.
      html = render_hook(view, "dismiss_new_key", %{})
      assert html =~ key
      assert has_element?(view, "#new-api-key")

      view |> form("#new-api-key-form", %{"stored" => "true"}) |> render_submit()

      refute has_element?(view, "#new-api-key")
      refute render(view) =~ key
    end
  end

  describe "backup codes" do
    defp set_up_2fa(conn) do
      user = create_user()

      {:ok, view, _} =
        conn
        |> log_in_user(user)
        |> Plug.Conn.put_session(:totp_verified_at, System.os_time(:second))
        |> live("/security")

      view |> element("button", "2FA") |> render_click()
      render_click(view, "start_setup", %{})
      secret = :sys.get_state(view.pid).socket.assigns.totp_secret
      render_hook(view, "verify_setup", %{"code" => NimbleTOTP.verification_code(secret)})
      view
    end

    defp shown_codes(view) do
      view
      |> element("#backup-codes-value")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-secret]")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end

    test "are shown in the card and can be copied and downloaded", %{conn: conn} do
      view = set_up_2fa(conn)
      codes = shown_codes(view)

      assert length(codes) == 10
      assert has_element?(view, "#backup-codes[phx-hook]")
      assert has_element?(view, "#backup-codes-copy[data-copy]")

      [href] =
        view
        |> element("#backup-codes-download[download='opscenter-backup-codes.txt']")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("href")

      assert "data:text/plain;charset=utf-8," <> encoded = href
      downloaded = URI.decode(encoded)

      for code <- codes, do: assert(downloaded =~ code)
      assert downloaded |> String.split("\n", trim: true) |> Enum.filter(&(&1 in codes)) == codes
    end

    test "stay until the user says they are stored", %{conn: conn} do
      view = set_up_2fa(conn)
      codes = shown_codes(view)

      render_hook(view, "confirm_backup_codes", %{})
      assert shown_codes(view) == codes

      view |> form("#backup-codes-form", %{"stored" => "true"}) |> render_submit()

      refute has_element?(view, "#backup-codes")
      refute render(view) =~ hd(codes)
    end
  end

  describe "revoked keys" do
    test "are hidden until asked for", %{conn: conn} do
      user = create_user()
      {:ok, live_key} = ApiKey.create(user.id, %{label: "still-good"}, actor: create_admin())
      {:ok, old_key} = ApiKey.create(user.id, %{label: "long-gone"}, actor: create_admin())

      old_key
      |> Ash.Changeset.for_update(:revoke, %{}, authorize?: false)
      |> Ash.update!(authorize?: false)

      view = conn |> open(user) |> api_keys_tab()

      assert has_element?(view, "#personal-api-key-#{live_key.id}")
      refute has_element?(view, "#personal-api-key-#{old_key.id}")
      assert text(view, "#toggle-revoked-keys") =~ "1"

      view |> element("#toggle-revoked-keys") |> render_click()
      assert has_element?(view, "#personal-api-key-#{old_key.id}")

      view |> element("#toggle-revoked-keys") |> render_click()
      refute has_element?(view, "#personal-api-key-#{old_key.id}")
    end

    test "there is no toggle when no key is revoked", %{conn: conn} do
      view = conn |> open(create_user()) |> api_keys_tab()
      create_key(view, "only")

      refute has_element?(view, "#toggle-revoked-keys")
    end
  end
end
