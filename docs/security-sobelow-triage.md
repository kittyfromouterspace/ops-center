# Sobelow triage

`mix sobelow --exit --skip` is a **pre-push gate** (`scripts/quality.sh prepush`). It
must exit 0. `.sobelow-skips` is a flat CSV of `finding,file:line,hash` with no
room for a reason, so this file is the reason.

Reviewed 2026-07-29, taking the skips file from **34 entries to 27**. Seven went
away because the finding was *fixed*, not muted.

## Rule

A finding leaves the skips file one of two ways:

1. **Fixed** — the code no longer does the thing. Preferred, always.
2. **Exempted in code** — a `# sobelow_skip [...]` comment *on the function*,
   directly above the call it covers, saying why it is safe and naming the test
   that fails if that stops being true.

An entry in `.sobelow-skips` with no entry here is not "accepted", it is
unreviewed. A hash in a CSV is invisible; that invisibility is how a real
traversal survived (see below).

## Fixed in this pass

| finding | what was actually wrong |
|---|---|
| `Traversal.FileModule` — `markdown_export.ex` | **A real vulnerability.** `MarkdownExport` sanitised its *title* fallback but interpolated `item.slug` into the export path verbatim. `slug` is `public? true` and accepted by `:create`/`:update`, so it arrives from `create_backlog_item`. A slug of `../../../../tmp/pwned` made `write_item/2` `mkdir_p!` + `write!` outside the repo on the next `mix ops_center.planning.export`. Both clauses now pass through `safe_component/1`; `number` uses `safe_number/1`, which strips traversal characters but preserves case (lower-casing would rename every `B-NNN-slug.md` already exported). |
| `SQL.Query` — `prune_reconciler_decisions.ex` | `DELETE FROM #{table}` with `#{ts_column}`/`#{extra_where}`. Callers all passed literals, so never exploitable — but nothing structural said so. Now one function per table with literal SQL at each `Repo.query` call site. |
| `SQL.Query` — `metrics_pruner.ex` | `WHERE #{where_clause}`. Same treatment. |
| `SQL.Query` — `replica_usage_sample_pruner.ex` | `DELETE FROM #{table}`. Same treatment. |
| `Traversal.FileModule` — `learning_loop.ex` | `sync_incidents/1` normalised its caller-supplied `incident_paths` but never allow-listed them, while `DocumentSync.sync_one/3` did — the exact drift `DocAllowlist`'s moduledoc warns about. `read_incident/1`'s fallback reads off disk, so any repo file could be ingested into agent memory as an "incident". Now gated by the same `DocAllowlist.allowed?/1`. |
| `Traversal.FileModule` — `runbook_controller.ex` | `/runbooks/:slug` is **public** (`:browser`, no auth) and had **no test**. The guard was a deny-list (`contains? ".."`). Replaced with containment: resolve the path, require it to still be under the runbook dir and end in `.md`. No bypass of the old guard was found — Phoenix percent-decodes before the controller, so `%2e%2e` arrives as `..` — but a deny-list is only as good as the author's imagination, and containment is checkable. |

Postgres cannot bind a table name as a parameter, so the SQL fixes required
writing the statements out. Note the SQL must be literal **at the `Repo.query`
call site**: hoisting it into a `delete_sql(table)` helper and passing the
result still trips the check, because the analyser cannot see where a variable
came from. Hence a closure per statement.

## Exempted in code

| where | why |
|---|---|
| `markdown_export.ex` `write_item/2` | Writing to a computed path is the function. Every component goes through `safe_number/1` / `safe_component/1` (`[A-Za-z0-9-]`), so `/`, `.` and `\` cannot survive. |
| `runbook_controller.ex` `show/2` | Read is reachable only via `safe_path/1`'s containment check. |
| `learning_loop.ex` `read_incident/1` | Reachable only via `sync_incidents/1`'s `DocAllowlist` gate. |
| `security_live.ex` `qr_code/1` | `XSS.Raw` on the 2FA setup QR code. The SVG is drawn by EQRCode from the otpauth URI; the account's address is encoded in the QR modules and is not in the markup (`totp_qr_test.exs`). Was a line-number entry in `.sobelow-skips` until B-5393 moved the code. |
| `steps/ui_lint.ex` `fix/1`, `counts/1`, `allowed/1` | `Traversal.FileModule` on the UI ratchet (B-5403), a gate step. It reads files found by `Path.wildcard` under fixed roots and reads/writes `.ui-lint-allow`, all inside the repo the gate runs in; no path comes from a request (`ui_lint_test.exs`). |

Each names its test. If someone weakens a filter, the test fails — the comment
cannot quietly become untrue.

## Accepted, still in `.sobelow-skips` (27)

### `SQL.Query` ×15 — analyser limitation

`postgres_monitor.ex` ×7, `build_claim.ex` ×2, `migration_lock_stuck.ex`,
`artifact_gc_stalled.ex`, `aggregator.ex` ×2, `memory.ex:524`, `memory.ex:503`.

All but one are a **variable holding a fully parameterised literal heredoc** —
`Repo.query(sql, [params])` where `sql` is a `"""…"""` above the call. There is
no interpolation; sobelow flags any non-inline query argument.

`memory.ex:503` is the exception and is still safe: it interpolates *generated
placeholder text* (`to_regclass($1) IS NOT NULL, …`) built from the
compile-time `@recollect_tables`, with the table names passed as bound params.

Not worth "fixing": inlining a 15-line heredoc into a call argument costs
readability and buys nothing.

### `DOS.BinToAtom` ×5 / `DOS.StringToAtom` ×3 — bounded inputs

Atom-table exhaustion needs *unbounded distinct* values. Every site is bounded:

- `topology.ex:100`, `firecracker_manager.ex:33`/`:38` — node names built from a
  server ordinal (`fusebox@10.80.N.1`). Bounded by the fleet.
- `sli_window.ex:354` — ETS table name from the compile-time SLI list.
- `build_queue_controller.ex:201` — looks request-reachable but is not:
  `build_targets/1` resolves names against `Map.new(all_servers)` and rejects
  nils, so `fusebox_node_for/1` only ever receives a `Server` **row from the
  DB**. Bounded by the servers table.
- `cluster_status.ex:98` — the `CLUSTER_NODES` env var.
- `firecracker_manager.ex:483` — an app-config cookie.
- `monitoring.ex:283` — module names via `Module.split/1`. Finite by
  construction.

### `Config.CSP` — false positive

A full policy **is** set, by `OpsCenterWeb.Plugs.SecurityHeaders`:
`default-src 'self'`, `frame-ancestors 'none'`, `base-uri 'self'`,
`form-action 'self'`, plus HSTS, `referrer-policy` and `permissions-policy`.
Sobelow looks for `put_secure_browser_headers` options and cannot see through a
custom plug.

### `CI.System` — `tarsnap.ex:209`, false positive

`System.cmd/3` with an argv **list** never invokes a shell, so no argument can
inject a command. The binary path comes from application config.

### `Config.HTTPS` — `config/prod.exs`, accepted architecturally

TLS terminates at HAProxy; the app serves plain HTTP on the fc-bridge behind it.
HSTS is set by `SecurityHeaders` above.

**Deliberately not changed.** `force_ssl` would 301 the plain-HTTP `/health`
check HAProxy uses, which is a known 503 on this fleet — see the
"force_ssl-503 lesson" in `docs/zero-drop-edge-spec.md`. Enabling it safely
means `rewrite_on: [:x_forwarded_proto]` plus health-check excludes, and that is
a deliberate, watched edge change, not a drive-by at the end of a security
sweep.

## Re-running this

```bash
MIX_ENV=dev mix sobelow --exit --skip   # the gate — must exit 0
MIX_ENV=dev mix sobelow                 # everything, including skipped
```

When a fix moves code, the line numbers in `.sobelow-skips` shift and its hashes
stop matching — the gate then fails on a finding you already reviewed. That is
the moment to prefer an in-code `# sobelow_skip` over re-adding a hash: the
annotation moves with the code.
