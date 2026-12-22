defmodule OpsCenter.Agent.WebhookPayload do
  @moduledoc """
  The body a notification webhook receives, by the kind of URL (B-9).

  Every notification is built as a Discord webhook body:
  `%{embeds: [...], content: optional mention}`. A Slack incoming webhook
  (`https://hooks.slack.com/...`) rejects that, so for a Slack URL the body is
  translated to Slack's format: `text` plus one legacy `attachment` per embed
  (colour bar, title, text, fields, footer, timestamp). Any other URL gets the
  Discord body unchanged.

  Slack treats `&`, `<` and `>` as control characters; they are escaped in
  everything that came from the notification. The page-tier `@ops` mention
  becomes `<!here>`, which notifies the channel's active members.

  Pure: no HTTP, no config.
  """

  @slack_host "hooks.slack.com"
  @fallback_text "OpsCenter notification"

  @doc "Is `url` a Slack incoming webhook?"
  @spec slack?(term()) :: boolean()
  def slack?(url) when is_binary(url) do
    match?(%URI{host: @slack_host}, URI.parse(url))
  end

  def slack?(_), do: false

  @doc "The body to post to `url` for the Discord-shaped `body`."
  @spec for_url(String.t(), map()) :: map()
  def for_url(url, body) do
    if slack?(url), do: to_slack(body), else: body
  end

  @doc "Which kind of webhook `url` is, for log lines (never log the URL itself)."
  @spec kind(term()) :: :slack | :discord
  def kind(url), do: if(slack?(url), do: :slack, else: :discord)

  defp to_slack(body) do
    embeds = List.wrap(get(body, :embeds))
    attachments = Enum.map(embeds, &attachment/1)

    %{text: text(get(body, :content), embeds), attachments: attachments}
  end

  defp text(content, embeds) do
    cond do
      present?(content) ->
        content |> escape() |> String.replace("@ops", "<!here>")

      title = Enum.find_value(embeds, &present(get(&1, :title))) ->
        escape(title)

      true ->
        @fallback_text
    end
  end

  defp attachment(embed) do
    [
      color: color(get(embed, :color)),
      title: escaped(get(embed, :title)),
      text: escaped(get(embed, :description)),
      fields: fields(get(embed, :fields)),
      footer: embed |> get(:footer) |> footer_text() |> escaped(),
      ts: ts(get(embed, :timestamp))
    ]
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp fields(nil), do: nil
  defp fields([]), do: nil

  defp fields(fields) when is_list(fields) do
    Enum.map(fields, fn f ->
      %{
        title: escape(to_string(get(f, :name) || "")),
        value: escape(to_string(get(f, :value) || "")),
        short: get(f, :inline) == true
      }
    end)
  end

  defp footer_text(%{} = footer), do: get(footer, :text)
  defp footer_text(text) when is_binary(text), do: text
  defp footer_text(_), do: nil

  defp color(n) when is_integer(n) and n >= 0 do
    "#" <> (n |> Integer.to_string(16) |> String.pad_leading(6, "0") |> String.upcase())
  end

  defp color(_), do: nil

  defp ts(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt)
      _ -> nil
    end
  end

  defp ts(%DateTime{} = dt), do: DateTime.to_unix(dt)
  defp ts(_), do: nil

  defp escaped(nil), do: nil
  defp escaped(s), do: s |> to_string() |> present() |> then(&(&1 && escape(&1)))

  defp escape(s) do
    s
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  defp present(s) when is_binary(s), do: if(String.trim(s) == "", do: nil, else: s)
  defp present(_), do: nil

  defp present?(s), do: not is_nil(present(s))

  # Bodies are built with atom keys; accept string keys too.
  defp get(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp get(_, _), do: nil
end
