# Secrets never reach a crash report (B-5166, core)

## Problem

A crashed fusebox VM process wrote a project's secrets (`bundle_map`) into
the log store (fixed in ops-center-host). The control plane has the same
flaw: `OpsCenter.VictoriaLogs.Logger` ships `inspect(report)` for every
report, and Elixir's translator keeps the raw report next to its text. So
any crashed process that holds secrets ships them: decrypted env maps, sealed
bundles, boot tokens, Cloak ciphers.

## Change

1. `OpsCenter.Redact`: a deep walk that replaces the value of sensitive
   keys with `"[REDACTED]"`.
   - Keys: `bundle_map`, `bundle`, `env_content`, `boot_token`, `token`,
     `cookie`, `password`, `secret`, `private_key`, `ciphers`.
   - Any string key that names a secret env var, by the same rule as
     `BundleMigration` (`_KEY`, `_SECRET`, `_PASSWORD`, `_TOKEN`,
     `_SIGNING_`, `CLOAK`, `PRIVATE_KEY`), so decrypted env maps are
     covered wherever they appear.
2. It is installed as the first `:logger` primary filter at boot, before
   the handlers and Elixir's translator.
3. The VictoriaLogs handler ships the translation, not the raw report.

## Tests

- Redaction of keys, env-name keys, structs, tuples; no change without
  secrets.
- Filter order, plus a GenServer crash-report event.
- A real crash under a supervisor with a canary in args and state: a raw
  capture handler sees the crash and no canary.
- The handler ships the translation.
