# Falco is behind upstream (detection ruleset or engine)

**Symptom:** `FalcoCurrencyCheck` reports that a host's Falco **detection rules**
or **engine** is behind what upstream publishes. One alert per
`(server, component)`:

```
falco/server4/rules    server4: Falco detection rules 5.1.0 are behind upstream 5.2.0
falco/server4/engine   server4: Falco engine 0.43.1 is behind the available 0.44.1
```

Notify tier, and it **stays lit** until the fleet moves. Like
`MajorVersionAvailable` and `HostUpdatesPending` this is a standing decision to
be scheduled, not an event — adopting a ruleset means reading a diff and
deploying it, which is a maintenance-window action, never a 3am page.

## Why this alert exists

Falco earns its keep by detecting *current* threats, so a Falco that is
predictable and stale is worth much less than the effort of running it. Both
halves had drifted, in opposite directions, and nobody noticed for six weeks:

* the **engine** floated on `state: latest` (an empty `falco_version` selects
  `latest`, not a pin), so editing a detection rule could upgrade the security
  agent fleet-wide as an undeclared side effect, and
* the **rules** had not moved since 2026-07-30, because
  `falcoctl-artifact-follow` is masked (B-836/B-873) and nothing replaced it.

B-1441 fixed the position. This alert is what stops it going stale again — a pin
is the mechanism that makes a bump *visible*, and without a detector it is just a
freeze. `MajorVersionAvailable` wrote the policy down first and names this exact
case: *"Falco sat on 0.43.1 while 0.44.1 shipped, on a security tool, because a
pin removed the question rather than answering it."*

## `rules` — adopting a new ruleset

Upstream publishes the stock ruleset as an OCI artifact, so this is not an apt
upgrade. **Do not fix it by unmasking `falcoctl-artifact-follow`** — that is what
hot-swapped detection rules on production hosts unattended and left the fleet in
per-host drift. Detect automatically, apply deliberately.

### The mask does not hold by itself (B-1541)

**The falco package unmasks `falcoctl-artifact-follow` on every install and every
upgrade, deliberately.** From `/var/lib/dpkg/info/falco.postinst`:

```
systemctl --system stop    'falcoctl-artifact-follow.service' || true
systemctl --system disable 'falcoctl-artifact-follow.service' || true
# unmask falcoctl if it was masked
systemctl --system unmask  falcoctl-artifact-follow.service   || true
```

That unmask is unconditional; the package re-masks only in a later conditional
branch that does not take on this fleet. So the role's `masked: true` holds only
until the next falco release — and B-1071 unpinned falco, so those now arrive
unattended. On 2026-09-12 the updater was found **active on all five core hosts**,
running ~9 h (server4: `Consumed 1.565s CPU time over 8h 48min`). Third
recurrence, after B-836 (server4/5, five weeks) and B-873 (server3, six weeks).

`roles/falco` now also installs `/etc/apt/apt.conf.d/99-falcoctl-keep-masked`, a
`DPkg::Post-Invoke` hook that re-asserts the mask after dpkg finishes. A systemd
drop-in cannot do this: the mask IS the unit-level symlink in
`/etc/systemd/system`, which is exactly what the postinst deletes.

**Diagnose on `FragmentPath`, not `is-active` alone.** A genuinely masked unit
reports `/dev/null`; the real distro path means the mask is gone:

```bash
systemctl show falcoctl-artifact-follow.service -p ActiveState -p FragmentPath --value
readlink /etc/systemd/system/falcoctl-artifact-follow.service   # want: /dev/null
```

**If you edit that apt hook, validate it before it lands.** APT's parser rejects
backslash-escaped double quotes (`Syntax error: Extra junk after value`), and a
bad file in `apt.conf.d` breaks *every* apt operation on the host — including the
unattended-upgrades run that installs security updates:

```bash
apt-config dump -c <file>   # must exit 0 and print the hook
apt-config dump             # on the host, after install: must still exit 0
```

```bash
# 1. What is available?  (falcoctl is installed on the hosts and reaches ghcr)
ssh -p 22 root@<host> "falcoctl artifact info falco-rules"

# 2. Fetch it into the repo, keeping it BYTE-IDENTICAL to upstream so the next
#    refresh stays a clean diff.
curl -sS -o infrastructure/roles/falco/files/falco_rules.yaml \
  https://raw.githubusercontent.com/falcosecurity/rules/falco-rules-<VERSION>/rules/falco_rules.yaml
echo "<VERSION>" > infrastructure/roles/falco/files/falco_rules.version
```

**3. READ THE DIFF.** This is the step that matters, and not only for new
detections. Upstream regularly absorbs exceptions we are carrying locally: the
entire 5.1.0 → 5.2.0 delta was upstream adopting our `systemd-executor`
exception as `systemd_sensitive_file_readers`, scoped *tighter* than ours. That
let us delete a local exception. Retained exceptions are pure liability —
permanently broader than needed, and nobody re-reviews them. `mix falco.check`
flags likely-redundant ones; confirm against a real captured event before
deleting (check `parent=` in the event output, not just the exepath).

**4. Check the engine requirement.** Rules declare `required_engine_version`, and
Falco refuses to load rules needing a newer engine than it has:

```bash
grep -m1 required_engine_version infrastructure/roles/falco/files/falco_rules.yaml
ssh -p 22 root@<host> "falco --version"   # engine_version_semver
```

If the ruleset needs more than the installed engine, the engine must move first.

**5. Validate the composition, then deploy.** `mix falco.check` runs the
structural check locally (it is also in the pre-push gate). On the host, validate
the **pair** — our overrides alone report a misleading `Invalid`, and gate on the
**exit code**, because the output format differs per host (server3 prints `Ok`;
the Firecracker hosts print JSON):

```bash
falco --validate /etc/falco/falco_rules.yaml --validate /etc/falco/rules.d/firecracker-host.yaml
echo "exit=$?"
```

Then deploy, and **refresh both FIM references** or B-851 will flag your own
change as drift:

```bash
cp /etc/falco/falco_rules.yaml            /etc/fusebox/security/declared_state/falco_rules.yaml
cp /etc/falco/rules.d/firecracker-host.yaml /etc/fusebox/security/declared_state/falco-firecracker-host.yaml
chown fusebox:fusebox /etc/fusebox/security/declared_state/falco*
systemctl restart falco && systemctl is-active falco
```

> Deploy this **surgically**, not with `ansible-playbook playbooks/site.yml
> --tags falco`. That play also re-baselines the nftables FIM reference, which
> genuinely differs from live (B-1442) — running it silently blesses a firewall
> diff nobody has read.

## `engine` — bumping Falco itself

The engine is a normal apt package but is **pinned** (`falco_version` in
`roles/falco/defaults/main.yml`), so apt will not move it and neither should
anything automatic. Bump the pin as a deliberate, reviewed change.

Three cautions:

* `state: present` will **not downgrade** a host that already floated ahead of
  the pin. Verify every host reports the same version afterwards.
* A Falco restart re-reads the driver. Confirm `systemctl is-active falco` and
  that events still flow (`FalcoSilent` covers the liveness half and will fire if
  they do not).
* The engine and the host kernel form a **pair** the pin alone cannot see.
  modern-bpf programs are BPF-verifier-tested per kernel, so an engine a release
  behind the kernel can hard-fail the moment a host activates a newer kernel:
  0.45.0's `signal_deliver` probe failed verification on 7.0.0-42 and
  crash-looped `falco-modern-bpf` every ~19 s for ~13 h across the 2026-10-29
  reboot wave (B-1441). Before a kernel-activation wave, land the engine bump
  first and canary one host into the new kernel — the checklist lives in
  [`host-updates-pending.md`](host-updates-pending.md) Step 3c.

### Stale engine alerts against a moved pin (seen after #273/#275, 2026-10-30)

A `falco_stale` engine alert naming a host as "one patch behind" (0.45.0 →
0.45.1) was handed off AFTER PRs #273 and #275 had already moved the pin to
0.45.2 — which contains the 0.45.1 fix (same-day release, libs/driver
unchanged) — with the fleet verified uniform on 0.45.2 on 2026-10-30. Do NOT
"clear" such an alert by moving the pin down to the alerted target: `state:
present` never downgrades, so the pin would sit permanently below the
installed fleet (the half-bumped state this page warns about). Re-verify the
host instead (`falco --version`, unit active, NRestarts=0) and close the alert
as stale; bump the pin only on a genuinely newer engine.

## When the alert says `unknown`

The host has no `/etc/falco/falco_rules.version` — it predates B-1441 or Ansible
never reached it. That is *not* "current"; it means currency cannot be
established. Deploy the version file to that host.

## If it will not clear

The job resolves an alert only for hosts it actually **inspected**. If a host's
RPC fails, its alerts are deliberately **held** rather than resolved — an
unreachable host says nothing about its versions. Check the job log:

```
FalcoCurrencyCheck: <host> probe failed (...) — holding its alerts rather than resolving them
FalcoCurrencyCheck: could not read the upstream ruleset index (...) — resolving nothing and reporting nothing
```

The second line means ghcr was unreachable. Nothing is compared and nothing is
resolved on **any** host in that case, by design: "cannot reach ghcr" must never
render as "we are current" (B-1426 / B-1430 / B-1439).

## Notes

- Backlog: B-1441 (adoption + pin), B-1444 (this detector). The queue lives in
  the DB, reachable over MCP.
- Rule: `OpsCenter.Monitoring.Rules.FalcoStale`, raised and resolved by
  `OpsCenter.Jobs.FalcoCurrencyCheck` (daily, 04:45). Ownership is exclusive —
  the monitoring tick never resolves these (`job_fired?`).
- Related: `FalcoSilent` covers Falco **liveness**; this covers **currency**. A
  Falco that is running but stale is silent in a way `FalcoSilent` cannot see.
