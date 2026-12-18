# site.yml reconciles the voter's firewall (B-4963 follow-up)

## Problem
`site.yml`'s nftables play targets `firecracker_hosts` only. The db voter
(`db_voters`) gets its minimal ruleset from `sentinel.yml` alone, so a full
`site.yml` run leaves the voter's firewall unreconciled, including the new
`external_access` policy.

## Change
- New play in `site.yml`, right after the firecracker_hosts nftables play:
  `hosts: db_voters`, `nftables_conf_template: nftables-sentinel.conf.j2`,
  same tags (`security, firewall, nftables`), same vault load. It gets the
  same safe apply (validate, login check, automatic rollback) as every
  nftables run.
- `sentinel.yml` stays as the voter's own baseline playbook.
- The maintenance planner keeps pointing voters at `sentinel.yml --tags nftables`
  (still correct); its comment notes that site.yml now applies it too.

## Tests (first)
- test/infrastructure/site_playbook_test.exs: parses site.yml and asserts
  a play for db_voters applies the nftables role with the sentinel template
  and carries the nftables tag; and no play applies the full template to
  db_voters.

## Rollout note
On an existing fleet, the next full `site.yml` starts managing the voter's
firewall: needs the `external_access` block first (swap checklist).
