# Brevo as a mail provider

## Problem
OpsCenter sends transactional mail (password reset, magic link, account
confirmation, alerts) only through Postmark. Installations that already use
Brevo cannot send mail. The From address is also not configurable from the
environment (`OpsCenter.Site.mailer_from/0` falls back to `ops@example.org`),
and Brevo rejects senders that are not verified in the account.

## Change
- `OpsCenter.Mailer.Provider.from_env/1`: a pure function from the environment
  to the Swoosh mailer config and the From address. `config/runtime.exs` calls it.
  - `BREVO_API_KEY` → `Swoosh.Adapters.Brevo` (already in Swoosh 1.31).
  - `POSTMARK_SERVER_TOKEN` → Postmark, unchanged.
  - Neither → `OpsCenter.Mailer.DisabledAdapter` (mail optional, unchanged).
  - Both set → explicit `MAIL_PROVIDER` (`brevo`, `postmark`, `none`) is
    required; boot fails with a clear message otherwise.
  - `MAIL_FROM_ADDRESS` / `MAIL_FROM_NAME` set `:mailer_from`. Brevo without
    `MAIL_FROM_ADDRESS` fails boot: a key with no verified sender is a
    misconfiguration, not "mail off".
- Ansible: `ops-center.env.j2` and the deploy playbooks render the Brevo key
  (`vault_brevo_api_key`) and the From address, each only when set.
- Docs: development.md, infrastructure.md, secret rotation runbook.

## Tests (first)
- test/ops_center/mailer/provider_test.exs: provider selection, empty
  strings as unset, conflicts, From parsing.
- A Brevo delivery test through Swoosh's Req client with a `Req.Test` stub:
  hits `/v3/smtp/email` with the `api-key` header and the configured sender.
