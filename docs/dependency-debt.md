# Dependency debt

Deps we chose *not* to bump during the monthly upgrade pass, with the reason and a revisit date.

| Dep | Current pin | Latest available | Reason held back | Revisit |
|---|---|---|---|---|
| `swoosh` | `~> 1.19` (1.19.7) | 1.25.2 | Blocked by `idna ~> 6.0` vs `idna ~> 7.0` conflict — swoosh pins `~> 6.0`, `jsv`/other deps pull `idna ~> 7.0`. Needs swoosh to widen its idna constraint upstream. | 2026-06 |
| `ash` | `~> 3.0` (3.27.8) | 3.29.1 | Not bumped during the ops-agent-memory docs/spec pass. Needs a dedicated Ash stack update with `mix deps.audit`, compile, resource snapshot/codegen review, and full precommit because Ash changes can alter generated resource behaviour. | Next Ash upgrade pass |
| `assent` | transitive (0.2.13) | 0.3.1 | `ash_authentication ~> 4.0` requires `assent > 0.2.0 and < 0.3.0`. | Next Ash auth upgrade |
| `websock_adapter` | transitive (0.5.9) | 0.6.0 | `phoenix ~> 1.8.7` requires `~> 0.5.3`. Blocked until Phoenix bumps its constraint. | Next Phoenix upgrade |
| `server_sent_events` | transitive (1.0.0) | 1.1.0 | `req_llm ~> 1.7` pins `~> 1.0.0`. Blocked until req_llm widens. | 2026-06 |
| `ash_ai` | `~> 1.3` (1.3.0) | 1.5.6 | Held for a dedicated Ash-stack pass (with `ash` above): minor bump, but it moves MCP tool-generation code — needs full gate + MCP tool tests together with the Ash bump, not a drive-by. | Next Ash upgrade pass |
| `bcrypt_elixir` | `~> 3.3` (3.3.2) | 4.0.0 | Major bump held pending changelog review + auth test pass (password hashing is on the login path; no urgency, no known issue at 3.3). | v1.1 dependency pass |
| `sobelow` | dev-only (0.16.0) | 0.20.0 | Scanner major bump held: new rules/fingerprints would invalidates the `.sobelow-skips` allowlist en masse. Bump together with a rescan + skip-table refresh in one reviewed change. | v1.1 dependency pass |
