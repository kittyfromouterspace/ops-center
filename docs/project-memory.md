# Project Memory

Per-project, cross-team memory for coding agents (Claude Code, Codex, OpenCode,
Gemini), served over the existing MCP endpoint. Realises B-244 (runtime/
agent-authored memory) + B-245 (write-capable MCP memory surface), extended with
per-project scoping. Built on **Recollect** — we reuse its scope/owner model,
hybrid vector+graph search, secret guardrails, and coding-agent learners rather
than inventing a store.

## What it is

A single shared memory store, scoped per project:

Scopes: a **project/group chain** plus two **global tiers** every project reads.

- **Project memory** — `scope_id = Project.id`. Specifics about one project.
- **Group (mission group / product family) memory** — a middle tier for a whole
  product family (e.g. `ops_center` = ops_center + fusebox + build_agent;
  `example_app` = example_app + example_app_ingest + example_app_build). Addressed with
  the reserved `group:<slug>` prefix. The group's `scope_id` is **derived**
  (`UUIDv5(namespace, slug)`), not stored — stable on every node, no schema.
  Membership is `Project.mission_group` (B-308).
- **Operational knowledge** — the reserved slug `"ops"`. ops_center's curated ops
  corpus (`docs/operational-knowledge`, synced by `DocumentSync`) + the
  in-cluster agent's operational memory (scope = `ContextBuilder.agent_scope_id/0`).
  A **global read tier**: every project/group search includes it, so each
  project's agents get fleet operational knowledge (recovery recipes, deploy
  traps) — without seeing other projects' memory.
- **Shared memory** — the reserved slug `"shared"`. The other global tier:
  free-form cross-team lessons that should surface everywhere.
- Reads expand and merge at the facade
  (`OpsCenter.Agent.Memory.search_for_project/3` → `resolve_read_scopes/1`),
  project/group results taking priority over the global tiers:
  - a **project** slug → project + its group (if any) + **ops** + **shared**;
  - `group:<slug>` → the group + **every member project** + **ops** + **shared**;
  - `ops` → ops only; `shared` → shared only.
- **The logical boundary.** A search for project X returns X (+ its family) +
  the two global tiers, but **never another project's scope**. So an agent working
  in the `example_app` repo (which addresses `project: "example_app"`) gets example_app
  + ops_center operational knowledge + shared, and never `other_app` — by
  construction, not by a permission check. It's a relevance boundary, not a
  security one (everyone is admin).
- Writes target exactly **one** scope (`resolve_scope/1`) — a project, a group
  (`group:<slug>`), `ops` (an operational lesson everyone reads), or `shared`. A
  write is never fanned out.
- `owner_id` is a single shared agent owner so the whole team shares one graph;
  authorship rides in `metadata.author` / `metadata.agent` / `metadata.project` /
  `metadata.group`.

## MCP tools

Exposed on `POST /mcp` (API-key auth), classified in `OpsCenter.Agent.Policy`:

| Tool | Action | Auth |
|------|--------|------|
| `search_memory` | `MemoryEntry.search` | any authenticated key (read) |
| `remember_memory` | `MemoryEntry.remember` | any authenticated key (write) |

Unlike the **admin-only** planning writes (backlog/docs), memory writes are open
to any issued user key — a coding agent working in a repo can both pull context
and record learnings. Authorization is on the action (`actor_present()`), not by
omission from the tool list.

Arguments (AshAi nests them under `"input"`):

- `search_memory` — `project` (slug, `"group:<slug>"`, or `"shared"`), `query`, optional `limit`.
- `remember_memory` — `project` (slug, `"group:<slug>"`, or `"shared"`), `content`, optional `tags`, `agent`.

Secret-bearing content is rejected by the shared guard
(`OpsCenter.Agent.Memory.possible_secret?/1`).

## For coding agents

When you touch a project's code:

1. **At task start**, pull context:
   `search_memory(project: "<slug>", query: "<what you're about to do>")`.
2. **On a durable learning** (a non-obvious gotcha, a fixed trap, a decision that
   isn't in the code/git), record it:
   `remember_memory(project: "<slug>", content: "...", agent: "claude_code")`.
   Use `project: "shared"` for lessons that apply across the fleet.

Project slugs are the `OpsCenter.Domain.Project` slugs (e.g. `ops_center`,
`example_app`, `other_app`).

## Background auto-learn

`mix ops_center.memory.harvest --project <slug>` reads this machine's
coding-agent transcripts via `Recollect.Learner.CodingAgent`, extracts memories,
and stores them under the project scope. `--dry-run` prints, `--out FILE` writes
JSONL (for transport/import), `--match STR` filters sessions by path, `--agent`
selects one agent. The DB-backed sink needs DB access (run in-cluster); remote
laptops export with `--out` and import server-side, or let their agents call
`remember_memory` directly.

## Code map

- `lib/ops_center/agent/memory.ex` — facade: `remember_for_project/3`,
  `search_for_project/3`, `resolve_scope/1`, the project+shared merge, secret guard.
- `lib/ops_center/agent/memory_entry.ex` — MCP resource (no data layer); the two
  generic actions.
- `lib/ops_center/domain.ex` — `tool :search_memory` / `tool :remember_memory`.
- `lib/ops_center/agent/policy.ex` — tool classification + `mcp_exposed_tools/0`.
- `lib/mix/tasks/ops_center.memory.harvest.ex` — the harvester.

## Roadmap

- **Phase 1 (done):** ops_center as the first project; tools + facade + harvester.
- **Phase 2:** onboard `example_app`; bulk-import existing `~/.claude/projects/`
  history (proper Claude-path → project-slug mapping); team rollout (per-user MCP
  keys). Then `other_app`.
