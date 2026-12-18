# Dependency upgrade cadence

**Schedule:** First Monday of each month, ~half-day budget.
**Owner:** Infrastructure lead.
**Source:** [S8 Dependency hygiene](../../docs/playbook/02-security.md#s8-dependency-hygiene).

## Procedure

1. **List candidates.**

       mix hex.outdated

   This returns every direct and transitive dep with a newer version available.

   Also run:

       mix deps.unlock --all && mix deps.get

   This resolves the entire dependency graph as if every pin were removed, showing what *would* ship if constraints were wide open. Discard the resulting `mix.lock` afterwards (do not commit a blanket `--all` unlock).

2. **Read changelogs.** For every dep with a non-trivial gap (multiple minor versions, or any major version), read the upstream CHANGELOG / GitHub releases. Note breaking changes, deprecations, security fixes.

3. **Widen constraints.** If the changelog shows a newer stable is safe, widen the pin in `mix.exs` rather than leaving the old pin. A version constraint is a snapshot of "what we knew when we last looked"; the upgrade pass is when we look again.

4. **Bump in thematic batches.** Group related deps:

   | Theme | Typical deps |
   |---|---|
   | Phoenix / LiveView | `phoenix`, `phoenix_live_view`, `phoenix_live_dashboard`, `phoenix_html`, `phoenix_ecto`, `phoenix_live_reload` |
   | Ash | `ash`, `ash_postgres`, `ash_authentication_phoenix`, `ash_oban`, `ash_json_api` |
   | Infrastructure | `oban`, `postgrex`, `ecto`, `req`, `jason`, `mint` |
   | Observability | `telemetry`, `telemetry_metrics_statsd`, `logger_json` |
   | JS / CSS | `esbuild`, `tailwindcss`, asset packages in `assets/` |

   Don't bundle unrelated themes — when something regresses, thematic batches make the bisect easier.

5. **Test each batch.** After each thematic batch:

       mix compile --warnings-as-errors
       mix test
       mix check

   If any test changes behavior, capture the changelog entry that explains why in the commit message.

6. **Commit per batch.** Each commit message includes:

   - The dep name and old→new version.
   - A link to the upstream changelog or release notes.
   - Any notable changes (deprecations, behaviour changes, new config keys).

7. **Push and deploy staging.** Before landing on main, deploy to a staging environment and verify smoke tests pass.

8. **Update `docs/dependency-debt.md`.** For any dep we chose *not* to bump (see "When NOT to upgrade" in S8.3), add a row to the debt table:

   ```
   | phoenix | ~> 1.7.0 | 1.8.0 | Breaking: requires LiveView 1.0 migration | 2026-08 |
   ```

## When NOT to upgrade

See [S8.3](../../docs/playbook/02-security.md#s83-when-not-to-upgrade):

- A breaking change requiring a migration we haven't designed → open a backlog item first.
- Upstream rewrite mid-flight (release-candidate versions) → wait for stable.
- Transitive dep pinned by a top-level dep that hasn't picked up the bump → pin the top-level dep, not the transitive.

## Verification

After each monthly pass, confirm:

- `mix compile --warnings-as-errors` is clean.
- `mix test` passes (all tests).
- `mix check` (credo, format, audit) is clean.
- No dep is more than two minor versions behind upstream stable without a `docs/dependency-debt.md` entry.
