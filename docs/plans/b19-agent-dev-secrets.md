# B-19: per-project dev secrets for the coding agent

Owner decisions (2026-12-23): secrets live only in Ops Center's vault, never
on the agent's disk. A project's secrets reach the agent only while it codes
on that project, and they are a separate DEV set, never production values.
The agent runs code it wrote and code from PRs; production credentials there
would be exposed, and for some projects reach special-category data.

## Core (this repo)

- **Where they live:** secrets under the service `dev/<slug>`, set on the
  Secrets screen like any other. Keys are env var names. Nothing else is
  ever returned: not the project's bindings, not another service.
- **Who may fetch:** a capability grant of a new type `:dev_secrets_reader`
  (capability `:read_dev_secrets`), issued to a project that opts in with
  `DEV_SECRETS=enabled` in its config (the Agents add-on), delivered as
  `OPS_CENTER_DEV_SECRETS_GRANT`. Same shape as the GitHub token minter
  (`GITHUB_MINT`). The shared internal bearer is refused.
- **Endpoint:** `POST /api/internal/dev-secrets/:slug` returns
  `{"project": slug, "env": {KEY: value}}` with `cache-control: no-store`.
  - Unknown project: 404. Platform project: 403 (no dev set by design).
  - Keys that are not env var names are skipped and named in `skipped`.
  - Rate limit per grant (30 a minute), 429 with `Retry-After`.
  - Each fetch writes an `OperatorAction` (`:dev_secrets_fetched`) on the
    project: the grant's subject and the key NAMES, never values. Logs carry
    the same, never values.
- **Docs:** `docs/addons.md` and a runbook entry: how to add a project's dev
  secrets and turn on the grant for the agent.

## Agent (ops-center-agent, separate PR)

- Fetch at job start for the job's project, keep in memory only (an ETS
  table owned by one process, keyed by the checkout path), merged into
  `Workspace.child_env/1` for that checkout, so tools and tests see them;
  nothing else does. Dropped in the job's `after`, with the checkout.
- Values never written to disk or logs; the struct holding them redacts
  itself in `inspect`.
- A failed fetch is not fatal: the job runs without dev secrets and says so.
- Agent-wide secrets (AI provider keys, `OPS_CENTER_TOKEN`) come as
  bindings on the agent's own project; quiet the `vault not unlocked:
  :no_keyfile` warning when the environment supplies them.

## Tests first

Core: a grant fetch returns exactly the `dev/<slug>` set; another service's
secret, an inactive key and a binding never appear; the shared bearer, a
wrong grant type, a platform project and an unknown project are refused; the
audit row names keys and holds no value; the 31st call in a minute is 429;
the grant env var is issued only with `DEV_SECRETS=enabled`.

## Decisions during the build

- Auth is a capability grant, not the add-on's `addons/<SLUG>_TOKEN`: that
  token only goes outward (core → add-on manifest). Grants are how add-ons
  call core (`GITHUB_MINT` pattern), and they are verified, scoped and
  stamped with their last use already.
- The grant is not scoped to one target project: the agent codes on many.
  The scope is the `dev/` service prefix, plus refusing platform projects.
- Audit uses `OperatorAction` (append-only, per project, visible where
  operators already look) rather than a new resource.
- The runbook entry lives in `docs/addons.md` next to the add-on set-up.
