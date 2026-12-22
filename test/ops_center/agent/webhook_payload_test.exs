defmodule OpsCenter.Agent.WebhookPayloadTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Agent.WebhookPayload

  @slack "https://hooks.slack.com/services/T000/B000/XXXX"
  @discord "https://discord.com/api/webhooks/1/abc"

  @alert_body %{
    content: "@ops — page-worthy alert fired",
    embeds: [
      %{
        title: "🔴 [CRITICAL] web/app",
        color: 0xE74C3C,
        fields: [
          %{name: "Tier", value: "PAGE", inline: true},
          %{name: "Message", value: "p99 > 2s & rising <fast>"}
        ],
        footer: %{text: "alert footer"},
        timestamp: "2026-12-22T12:00:00Z"
      }
    ]
  }

  describe "slack?/1" do
    test "only hooks.slack.com" do
      assert WebhookPayload.slack?(@slack)
      refute WebhookPayload.slack?(@discord)
      refute WebhookPayload.slack?("https://example.com/hooks.slack.com/services/x")
      refute WebhookPayload.slack?("https://hooks.slack.com.example.com/services/x")
      refute WebhookPayload.slack?(nil)
    end
  end

  describe "for_url/2" do
    test "a Discord URL gets the body unchanged" do
      assert WebhookPayload.for_url(@discord, @alert_body) == @alert_body
    end

    test "a Slack URL gets text and one attachment per embed" do
      body = WebhookPayload.for_url(@slack, @alert_body)

      assert body.text == "<!here> — page-worthy alert fired"
      assert [att] = body.attachments
      assert att.color == "#E74C3C"
      assert att.title == "🔴 [CRITICAL] web/app"
      assert att.footer == "alert footer"
      assert att.ts == DateTime.to_unix(~U[2026-12-22 12:00:00Z])

      assert att.fields == [
               %{title: "Tier", value: "PAGE", short: true},
               %{title: "Message", value: "p99 &gt; 2s &amp; rising &lt;fast&gt;", short: false}
             ]

      refute Map.has_key?(body, :embeds)
    end

    test "without a mention the first title is the text" do
      body = WebhookPayload.for_url(@slack, Map.delete(@alert_body, :content))
      assert body.text == "🔴 [CRITICAL] web/app"
    end

    test "description becomes the attachment text, escaped" do
      body =
        WebhookPayload.for_url(@slack, %{
          embeds: [%{title: "A & B", description: "x < y", color: 0x2ECC71}]
        })

      assert body.text == "A &amp; B"
      assert [%{title: "A &amp; B", text: "x &lt; y", color: "#2ECC71"}] = body.attachments
    end

    test "a mention's own text is escaped, the <!here> is not" do
      body = WebhookPayload.for_url(@slack, %{content: "@ops — a<b", embeds: []})
      assert body.text == "<!here> — a&lt;b"
    end

    test "several embeds, missing optional keys" do
      body =
        WebhookPayload.for_url(@slack, %{embeds: [%{title: "one"}, %{description: "two"}]})

      assert [%{title: "one"} = a, %{text: "two"} = b] = body.attachments
      refute Map.has_key?(a, :color)
      refute Map.has_key?(a, :ts)
      refute Map.has_key?(b, :title)
    end

    test "string keys are understood too" do
      body =
        WebhookPayload.for_url(@slack, %{
          "embeds" => [
            %{"title" => "t", "fields" => [%{"name" => "n", "value" => "v", "inline" => true}]}
          ]
        })

      assert [%{title: "t", fields: [%{title: "n", value: "v", short: true}]}] = body.attachments
    end

    test "a body with neither content nor embeds still has text" do
      assert %{text: "OpsCenter notification", attachments: []} =
               WebhookPayload.for_url(@slack, %{})
    end
  end
end
