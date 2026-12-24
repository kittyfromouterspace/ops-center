# B-5306: a GitHub token toggle that set_config_key accepts

B-54 opts a project into core-minted GitHub tokens with
`"GITHUB_TOKEN_MINT" => "enabled"` in `Project.config`. `set_config_key`
refuses that key: `SecretShape` treats any key with a `TOKEN` word as a
secret (B-389). So the toggle can only be set in the UI, and `get_env` shows it
redacted.

## Change

- The toggle is renamed **`GITHUB_MINT`** (like `SSH_CERT_MINT`). The rule
  doesn't match it, so `set_config_key(project, "GITHUB_MINT", "enabled")`
  works over MCP and `get_env` shows it plainly.
- `GITHUB_TOKEN_MINT=enabled` keeps working (either name turns the grant
  on), so a project set up in v1.1.38 keeps its grant.
- No exception in `SecretShape`: the security rule stays as it is.
- Docs: `docs/github-app.md` names the toggle; `docs/upgrading.md` notes the
  rename under "Next release".

## Tests first

- `GITHUB_MINT=enabled` delivers `OPS_CENTER_GITHUB_TOKEN_GRANT`; the old
  name still does; neither set → no grant.
- `set_config_key` accepts `GITHUB_MINT` and still refuses `GITHUB_TOKEN_MINT`
  and real secret names.

## Out of scope

Over MCP every FleetControl refusal (`{:error, "…"}`) is rendered as
"internal error (unhandled): …" by `McpToolErrors` (the UnknownError impl),
although the text is a deliberate refusal. That affects every tool, so it gets
its own ticket (B-5308).

## Decisions during the build

- `GITHUB_MINT`, not a SecretShape allow-list: the security rule keeps no
  exception, and the name matches `SSH_CERT_MINT`.
- Only the value `enabled` turns it on, under either name (a test pins that
  `true` doesn't).
- The released v1.1.38 entry in docs/upgrading.md stays as written; the
  rename is noted under "Next release".
