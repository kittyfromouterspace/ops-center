# B-70: plug 1.20.6 → 1.21.0

## Why

`mix deps.get` reports EEF-CVE-2026-155471 (GHSA-98gh-x2cw-f3v8) against
plug 1.20.6: files uploaded through Plug.Upload are written to a temporary
directory that every local user can read. plug 1.21.0 fixes it.

Core takes no file uploads itself (no Plug.Upload, allow_upload or
consume_uploaded in lib/), but Plug still parses multipart requests by
default, so the fix is worth having.

## What

1. `mix deps.update plug`. plug is transitive (through Phoenix); there is no
   mix.exs change. Only the plug line in mix.lock may change.
2. Read plug's 1.21.0 changelog for anything that breaks.
3. Add a line to docs/upgrading.md under v1.1.44.

## Test

A dependency bump with no behaviour change of ours, so there is no new test.
The full gate (5700+ tests, including the endpoint and LiveView suites) is
the check.
