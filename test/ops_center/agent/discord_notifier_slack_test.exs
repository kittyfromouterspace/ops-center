defmodule OpsCenter.Agent.DiscordNotifierSlackTest do
  # Global app env (webhook URL, HTTP stub): not async.
  use ExUnit.Case, async: false

  alias OpsCenter.Agent.DiscordNotifier

  setup do
    prev_url = Application.get_env(:ops_center, :discord_webhook_url)
    prev_opts = Application.get_env(:ops_center, :webhook_http_opts)

    Application.put_env(:ops_center, :webhook_http_opts,
      plug: {Req.Test, __MODULE__},
      retry: false
    )

    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:posted, conn.host, conn.request_path, Jason.decode!(raw)})
      Plug.Conn.send_resp(conn, 200, "ok")
    end)

    on_exit(fn ->
      restore(:discord_webhook_url, prev_url)
      restore(:webhook_http_opts, prev_opts)
    end)
  end

  defp restore(key, nil), do: Application.delete_env(:ops_center, key)
  defp restore(key, value), do: Application.put_env(:ops_center, key, value)

  test "a Slack default webhook receives a Slack body" do
    Application.put_env(
      :ops_center,
      :discord_webhook_url,
      "https://hooks.slack.com/services/T0/B0/X"
    )

    assert :ok = DiscordNotifier.notify_situation_digest("Daily digest", "two lines & more")

    assert_receive {:posted, "hooks.slack.com", "/services/T0/B0/X", body}, 2_000
    assert body["text"] == "📋 Daily digest"

    assert [
             %{
               "title" => "📋 Daily digest",
               "text" => "two lines &amp; more",
               "color" => "#95A5A6"
             }
           ] =
             body["attachments"]

    refute Map.has_key?(body, "embeds")
  end

  test "a Discord default webhook still receives embeds" do
    Application.put_env(
      :ops_center,
      :discord_webhook_url,
      "https://discord.com/api/webhooks/1/abc"
    )

    assert :ok = DiscordNotifier.notify_situation_digest("Daily digest", "two lines")

    assert_receive {:posted, "discord.com", "/api/webhooks/1/abc", body}, 2_000
    assert [%{"title" => "📋 Daily digest", "description" => "two lines"}] = body["embeds"]
    refute Map.has_key?(body, "attachments")
  end
end
