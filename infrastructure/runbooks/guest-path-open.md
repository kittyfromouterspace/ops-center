# Guest path open — a should-be-closed guest-isolation path succeeded (B-2723)

An alert of type `guest_path_open` means the internal path canary
(`guest-path-canary.timer`, every 5 minutes on every firecracker host) drove a
probe **from inside a real guest** — through the local unmarked tenant VM —
along a path that the H1a/H2/H3 hardening closes, and the connection
**succeeded**:

| path | probe | expected |
|---|---|---|
| H2 local | guest → own host fc-bridge IP :9200/:4369 | dropped (b2714) |
| H2 mesh | guest → peer host WG IP :9200 | dropped at source (b2714) |
| H3 L2 | guest → another project's VM, same bridge | dropped (b2715) |
| H1a UDP | guest → peer WG IP :4789/udp | forward-drop counter increments (b2712) |

The alert names the host, the guest VM, the target and the outcome. This is
page-tier security: the failing path is the exact one whose closure separates
a compromised guest from host root (H2) or from other tenants (H3).

## First 10 minutes

1. Read the alert metadata: `vm`, `target`, `outcome`, and `path`
   (`H1a-vxlan-injection` for the UDP variant).
2. On the named host, diff the live ruleset against the repo template:

       nft list ruleset > /tmp/live.nft
       git -C ~/code/ops_center diff --no-index \
         <(cat infrastructure/roles/nftables/templates/nftables.conf.j2) /tmp/live.nft
       # (template renders per host — prefer the render check:
       #  scripts/render-nftables-check.sh <host>)

3. Check ordering, not just presence: the b2712/b2714 drops must sit BEFORE
   the broad `iifname "fc-bridge"` accepts (nft stops at the first verdict —
   B-2712 shipped precisely because an earlier drop sat after the accepts and
   was unreachable).

## Usual causes

- **A hand edit or an old ruleset on the host** — someone loaded an older
  `/etc/nftables.conf` (or a rogue standalone load, the B-070 class). Fix:
  re-apply from Ansible, `ansible-playbook playbooks/site.yml -t nftables -l <host>`,
  then confirm the canary's next cycle is clean.
- **A template regression** — a deploy reordered or dropped the guard rules.
  The render check (`scripts/render-nftables-check.sh`) asserts rules-identical
  renders; a template change that moved the drops would show in review. Fix the
  template and ticket it against B-1459.
- **A genuinely new path** — something legitimately needs the flow that the
  probes now cover. That is a policy decision: relax the PROBE (and document
  why on B-2723), never the firewall rule, without a design call.

## After fixing

The alert ages out via its 1 h TTL once a cycle no longer sees the path open.
Acknowledge with a reason while investigating. If the same path reopens
repeatedly, look at what deploys touched nftables on that host (deploy
timeline) — that is the B-1459 fixture's job to catch, and this canary is its
runtime signal.

## Context

- Canary: `roles/guest_path_canary` — per-host timer, probes through the local
  unmarked guest via `fusebox-ctl ssh` (guest classes are configured in
  `host_vars/serverN.yml`).
- The UDP/H1a probe is judged on the b2712 forward-drop COUNTER delta, not on
  the guest's view (a UDP drop is silent from the sender's side).
- H1b (masquerade) paths are not probed until B-2713 ships — the masquerade is
  still fleet posture, so peer PG 5432 / cross-host guest paths are
  legitimately open today.
- Runbooks next door: `public-exposure.md` (external scan),
  `vm-sandbox-regression.md` (sandbox guard).
