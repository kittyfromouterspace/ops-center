# Notifications to Slack incoming webhooks as well as Discord

## Problem
Every notification (deploy, alert, recovery, situation, digest, suppression
expiry, noise report, agent finding) is built as a Discord webhook body,
`%{embeds: [...], content: mention}`, and posted by
`DiscordNotifier.send_webhook/2`. An installation whose team works in Slack can
store a Slack incoming-webhook URL in the same settings, but Slack rejects the
Discord body on every post and the failure is only logged: notifications go
nowhere, silently.

A Slack incoming webhook needs only one private Slack app with the "Incoming
Webhooks" feature; that app holds one URL per channel. No bot, no OAuth scopes.
So the platform needs no Slack app logic, only Slack's message format.

## Change
1. **`OpsCenter.Agent.WebhookPayload`** (pure):
   - `slack?(url)`: the URL's host is `hooks.slack.com`.
   - `for_url(url, body)`: the Discord body unchanged for any other URL; for
     a Slack URL a Slack body:
     - `text`: the mention line with `@ops` turned into `<!here>`, else the
       first embed's title (the notification text Slack shows in a push);
     - one `attachment` per embed: `color` as `#RRGGBB`, `title`, `text`
       (the description), `fields` (`title`/`value`/`short` from
       `name`/`value`/`inline`), `footer`, `ts` (Unix seconds from the
       ISO 8601 timestamp);
     - `&`, `<`, `>` escaped in every piece of text that came from the
       notification (Slack's control characters), before `<!here>` is added.
2. `send_webhook/2` posts `WebhookPayload.for_url(url, body)`. Log lines say
   "notification webhook" and name the kind (discord/slack), never the URL.
   Req options come from `:ops_center, :webhook_http_opts` (default `[]`) so
   tests can stub HTTP.
3. Wording: the project settings placeholder and the
   `ops_center.set_discord_webhook` help say "Discord or Slack". Setting
   keys stay as they are (`discord_webhook_url`, `DISCORD_WEBHOOK_OPS`): no
   migration, nothing to set.

## Not in scope
Slack Block Kit, threads, interactive buttons, a bot token. The fleet
default and every project webhook can each be Discord or Slack.

## Tests
- `WebhookPayload`: Discord URL → unchanged body; Slack URL → text,
  attachment colour/title/text/fields/footer/ts; page mention → `<!here>`;
  no mention → the title as text; escaping of `&<>`; several embeds; a body
  with no embeds; a URL on another host that merely contains "slack" is not
  Slack.
- `DiscordNotifier` end to end with `Req.Test`: a Slack URL receives a Slack
  body, a Discord URL the Discord body.
