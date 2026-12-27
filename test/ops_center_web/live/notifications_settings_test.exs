defmodule OpsCenterWeb.NotificationsSettingsTest do
  @moduledoc """
  B-9: System settings sees the fleet default webhook wherever it is stored
  (config or the encrypted secret store), names its kind (Discord or Slack)
  and never shows the URL. B-5401: the section is "Webhooks" on the
  Integrations tab; "Notifications" is the personal page only.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory

  @slack "https://hooks.slack.com/services/T0/B0/not-a-real-token"

  setup do
    saved = Application.fetch_env(:ops_center, :discord_webhook_url)
    Application.delete_env(:ops_center, :discord_webhook_url)

    on_exit(fn ->
      case saved do
        {:ok, v} -> Application.put_env(:ops_center, :discord_webhook_url, v)
        :error -> Application.delete_env(:ops_center, :discord_webhook_url)
      end
    end)

    %{admin: Factory.create!(:admin)}
  end

  defp open_tab(conn, admin) do
    {:ok, view, _} = conn |> log_in_user_confirmed(admin) |> live(~p"/settings")
    assert has_element?(view, "#settings-webhooks")
    view |> element("#settings-webhooks") |> render()
  end

  test "a Slack default in the secret store shows as configured, kind Slack, URL hidden",
       %{conn: conn, admin: admin} do
    :ok =
      Secret.set_secret("discord", "DISCORD_WEBHOOK_OPS", @slack, "fleet default", authorize?: false)

    html = open_tab(conn, admin)
    assert html =~ "Configured"
    assert html =~ "Slack"
    refute html =~ "not-a-real-token"
    refute html =~ "hooks.slack.com/services"
  end

  test "nothing stored shows Not set", %{conn: conn, admin: admin} do
    html = open_tab(conn, admin)
    assert html =~ "Not set"
    # Both places a default can live are named (config env var or secret store).
    assert html =~ "DISCORD_WEBHOOK_URL"
    assert html =~ "DISCORD_WEBHOOK_OPS"
  end

  test "no tab or section on this page is called Notifications", %{conn: conn, admin: admin} do
    {:ok, view, html} = conn |> log_in_user_confirmed(admin) |> live(~p"/settings")
    refute has_element?(view, "[role=tab]", "Notifications")
    refute has_element?(view, "[role=tab]", "NOTIFICATIONS")

    headings =
      html |> LazyHTML.from_document() |> LazyHTML.query("main h2, main h3") |> LazyHTML.text()

    refute headings =~ ~r/notifications/i
  end
end
