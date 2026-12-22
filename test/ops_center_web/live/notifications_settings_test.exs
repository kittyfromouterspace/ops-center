defmodule OpsCenterWeb.NotificationsSettingsTest do
  @moduledoc """
  B-9: Settings → Notifications sees the fleet default webhook wherever it is
  stored (config or the encrypted secret store), names its kind (Discord or
  Slack) and never shows the URL.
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
    render_click(view, "change_tab", %{"tab" => "notifications"})
    render(view)
  end

  test "a Slack default in the secret store shows as configured, kind Slack, URL hidden",
       %{conn: conn, admin: admin} do
    :ok =
      Secret.set_secret("discord", "DISCORD_WEBHOOK_OPS", @slack, "fleet default", authorize?: false)

    html = open_tab(conn, admin)
    assert html =~ "CONFIGURED"
    assert html =~ "Slack"
    refute html =~ "not-a-real-token"
    refute html =~ "hooks.slack.com/services"
  end

  test "nothing stored shows NOT SET", %{conn: conn, admin: admin} do
    html = open_tab(conn, admin)
    assert html =~ "NOT SET"
    # Both places a default can live are named (config env var or secret store).
    assert html =~ "DISCORD_WEBHOOK_URL"
    assert html =~ "DISCORD_WEBHOOK_OPS"
  end
end
