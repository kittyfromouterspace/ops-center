# B-56: Recollect 1.0.1 → 1.0.3

## Why

Core pins recollect 1.0.1. Since then:

- **1.0.3, search:** `Recollect.Search.search/2` matched the vector leg
  against `{:ok, _}`. When the embedding provider fails (402 insufficient
  credits, 429, timeout, DNS) it raised a MatchError into the caller. Core's
  `OpsCenter.Agent.Memory.search/2` and `search_for_project/3` don't rescue, so
  an OpenRouter outage takes down every memory search, the `search_memory` MCP
  tool and agent context building with it. 1.0.3 degrades to keyword search
  and emits `[:recollect, :search, :vector, :error]`.
- **1.0.3, git learner:** commits with a multi-line body or a `|` were dropped.
- **1.0.2/1.0.3, migration manifest:** three 20260903 versions were wrong in
  `priv/recollect_migrations.manifest.json`. No new migrations; core already
  mirrors these, so its schema stays as it is.

## What

1. `mix deps.update recollect` → lock at 1.0.3 (`~> 1.0` already allows it).
2. Refresh the mix.exs comment, which still describes a sha pin.
3. `mix recollect.migration_status`: no drift.

## Test first

`test/ops_center/agent/memory_embedding_outage_test.exs`: with an embedding
provider that returns `{:error, {:http, 402, ...}}`, `Memory.search/2` and
`Memory.search_for_project/3` return `{:ok, context_pack}` (keyword fallback)
instead of raising. Red on 1.0.1, green on 1.0.3.
