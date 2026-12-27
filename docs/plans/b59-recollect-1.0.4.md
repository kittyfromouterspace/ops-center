# B-59: Recollect 1.0.3 → 1.0.4

## Why

On Postgres, Recollect's keyword search selected `1.0 AS score`. Postgres
types that literal `numeric`, so Postgrex returned a `%Decimal{}`, and
`Recollect.Search.ContextFormatter.format/1` raised `ArithmeticError` on
`Float.round(score / 1, 3)`.

Every search whose results included keyword entries crashed when the context
pack was formatted. When the embedding provider is missing or failing, search
is keyword-only, so then every search crashed. On an installation without an
embedding key, the `search_memory` MCP tool failed this way.

Recollect 1.0.4 (published 2026-12-26) selects `1.0::float8` and formats a
float, integer or `Decimal` score. It has no migration and no API change.

## What

1. `mix deps.update recollect` → lock at 1.0.4 (`~> 1.0` already allows it).
2. `mix recollect.migration_status`: no drift.
3. `docs/upgrading.md`: a v1.1.44 entry.

## Test first

`test/ops_center/agent/memory_keyword_format_test.exs`: with an embedding
provider that fails, remember an entry, search for it (keyword fallback) and
format the pack with `Memory.format_context/1`. It must return the formatted
text, not raise. Red on 1.0.3, green on 1.0.4.

## Done when

- The test is green, and the full gate passes.
- After the v1.1.44 rollout, `search_memory` on a production installation
  returns results without error; then ship B-56 and B-59.
