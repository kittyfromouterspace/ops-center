# B-39 (role): deliver each host's own grant

The fusebox role writes `OPS_CENTER_HOST_GRANT` into the fusebox env file
(0600, owner fusebox) when the operator's secret store holds one for this
host: `vault_host_grants[inventory_hostname]`. Otherwise it writes nothing,
and the host keeps the shared bearer.

Order for an operator:
1. Generate a token per host and store it in the vault.
2. Seat its SHA-256 with `register_host_grant`.
3. Run the fusebox role (env tag) one host at a time.
4. Watch the `internal shared bearer used` log for that host's address.

Tests: the template carries the conditional line; the default looks up
`vault_host_grants` by `inventory_hostname` with an empty fallback; a
jinja2 render shows the line with a grant and none without.
