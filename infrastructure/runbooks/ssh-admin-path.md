# The host-SSH admin path (B-2721 / H9 — B-2830)

**As of 2026-11-16 (B-2830): root SSH to core hosts (server3–server7) is CLOSED.**
`PermitRootLogin no` on the WAN/WAN-port; the ONLY root key still accepted is
the meili ZFS replication forced-command key, from WireGuard addresses
(`Match Address 10.80.0.0/16` → `forced-commands-only`).

## What to use instead of `root@host -p 22`

* **Humans** — your named admin account (the ops_center admin list is the
  source of truth; keys come from your `github.com/<user>.keys`):

      ssh -p 22 <github-username>@<host>
      sudo -n <command>        # NOPASSWD sudo


* **Agent sessions** — the short-lived cert channel. Mint per run
  (`mint_host_ssh_cert` on the ops_center MCP / `POST /api/internal/ssh-cert`)
  and `ssh -i <key> -o CertificateFile=<key>-cert.pub ops-agent@<host>`.
  The principal is always `ops-agent` (NOPASSWD sudo); the credential dies at
  expiry. `ssh_mutation` remains policy-forbidden for the ops agent.

* **Ansible** — connects as `ops-admin` + `become` (the group_vars
  `ansible_user` flip, B-2830).

* **The meili ZFS replication** — unchanged: the forced-command key from
  WireGuard only (verified live during the flip, 2026-11-16).

## Runbook examples in this directory

Older runbooks still show `root@host -p 22` in examples. Read them as
`<github-username>@host -p 22` + `sudo` — the commands are otherwise
unchanged. Project nodes (off-mesh) KEEP root SSH by their
own baseline (project_node_baseline) — those examples still mean literally
root. Per-runbook rewrites are incremental; if a runbook you follow has a
stale root path, fix that page in the same change you follow it.

## Related tickets

* B-2721 (H9 parent, design) · B-2831 (P1 accounts/CA) · B-2829 (P2 cert
  endpoint) · B-2828 (P3 agent channel) · B-2830 (this flip).
* Operational gotcha: `systemctl reload ssh` does NOT re-read sshd config —
  the flip required a RESTART (B-2829 finding). Any sshd change must be
  verified live (`sshd -T` + a real auth probe), not trusted from the reload.
