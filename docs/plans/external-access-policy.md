# Plan: external access policy at onboarding (B-4963)

## Goal
The operator decides at onboarding how fleet hosts can be reached from the
internet over SSH: the port, the allowed source networks, and optionally
port knocking. One required inventory block drives every place that cares.

## Parameter (inventory `group_vars/all.yml`)
```yaml
external_access:
  ssh:
    port: 22             # sshd, firewall, fail2ban
    sources: []          # REQUIRED: CIDRs (IPv4/IPv6), or [any]
    knock:
      enabled: false     # sequence lives in the vault: vault_ssh_knock_sequence
      step_timeout: 10   # seconds allowed between two knocks
      open_timeout: 30   # seconds a source may open new SSH connections after the full sequence
```
`ssh_port` is derived from it. SSH over the WireGuard mesh (host to host) is
not affected.

## Steps (tests first)
1. Firewall model:
   - The nft text parser understands set-add statements (`add @set { ip saddr }`), so knock rules evaluate instead of reading as indeterminate.
   - Unit tests come first.
2. Flow matrix:
   - The `internet` zone (a source outside the allowed list) loses tcp/22.
   - A new `internet_admin` zone (inside the list) keeps it.
   - The offline render takes explicit test vars (`infrastructure/firewall/render-vars*.yml`), so the example inventory can keep `sources: []` (must be set).
   - A second scenario with knocking enabled: no zone reaches tcp/22 without knocking, and the knock ports are dropped.
   - The gate step runs both scenarios. It fails first, then the templates are changed.
3. Templates:
   - `nftables.conf.j2` and `nftables-sentinel.conf.j2` render WAN SSH from the source list, and the knock sets and rules when enabled.
   - Web and WireGuard ports are unchanged.
4. Validation (runs before the firewall or sshd is touched):
   - `sources` is non-empty, and each entry is a CIDR or `any` (`any` stands alone).
   - The port is valid and does not collide with other public ports.
   - Knock: at least 3 distinct ports in the vault, none of them a public port.
   - Lockout guard: the controller's address (as the host sees it) is inside `sources`.
5. Apply safety:
   - Keep the previous ruleset.
   - After the reload, the controller opens a fresh SSH connection (knocking first when enabled).
   - If that fails, restore the previous ruleset and fail the play.
6. Knock client:
   - `infrastructure/scripts/ssh-knock.sh` for people.
   - A ProxyCommand form for Ansible (`ansible_ssh_common_args`), so playbooks knock by themselves.
7. Docs:
   - The example inventory and the infrastructure README/playbook.
   - The fresh-fleet bring-up notes.
   - The mgmt template inherits the example through `scripts/new-inventory.sh`.

## Verification
- Failing tests first for the parser and the matrix.
- `firewall_check` covers both scenarios; `lint_ansible` passes; syntax check passes; full gate before merge.

## Notes
Port knocking keeps scanners and log noise away. It is not authentication:
anyone who can watch the traffic sees the sequence. Key-only SSH, `sources`
and fail2ban remain the controls.
