# Activating a staged secret binding over MCP (B-20)

## Problem

`set_secret` stages a binding INACTIVE (no value ever passes through MCP) and
tells the operator to activate it afterwards, "or set_binding to (re)create it
active". There is no activate tool, and `set_binding` on the same project and
env var always calls `ContainerBinding` `:create`, which hits the
`unique_project_env_var` identity: the MCP reply is an internal error with Ash
breadcrumbs. The only way out was `remove_binding` + `set_binding`, which drops
the mapping in between and fires two config-hash recomputes per key.

## Change

1. `set_binding` upserts: when a binding for (project, env var) exists, it is
   updated through `ContainerBinding` `:update` (target service/key, `via`,
   `is_active: true`) instead of created. One write, one recompute; the
   existing `SyncIntentAfterBinding` and `EmitChange` changes still run.
   The reply says whether it bound, activated or updated, and notes when the
   secret value is not set yet (fingerprint only; nothing is decrypted).
2. `set_secret`'s guidance names what works: "run set_binding with the same
   arguments to activate it". The action descriptions say so too.
3. A remaining failure (for example an invalid `via`) is returned as a plain
   refusal, as before; no new paths.

## Tests (first, failing)

- `set_secret` then `set_binding` with the same arguments: the binding is
  active, still one row, and the reply says activated.
- `set_binding` on an existing active binding with a new target: one row,
  updated target and `via`.
- `set_secret` guidance names `set_binding`.
