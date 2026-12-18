# Agent remediation: owners, the recycle_vm action, graduation (B-1608)

Every monitoring rule declares **who remediates its alerts**
(`OpsCenter.Monitoring.Rule.remediation/0`, B-1610). The infrastructure agent
(the coding-agent service's SRE sweep) routes on that declaration, not on its own judgement.

| owner | meaning | who acts |
|---|---|---|
| `converger` | a deterministic self-heal already fixes it (reconciler, a Converger, a Job) | nobody; an alert that outlives the mechanism's grace means the self-heal is failing |
| `agent` | the agent remediates it through the named `action` | the agent proposes; a human approves (or policy, once graduated) |
| `human` | a human by **policy**: security tier, majors, logins, capacity, data-loss judgement | a human; the agent reports only |
| `gap` | a human **today**, only because no fenced primitive exists yet | a human; the `note` names the missing primitive (B-1608 shrinks this set) |

## Status checks

```text
# MCP (any key): the whole map + counts per owner
remediation_coverage

# Every active alert carries its row
active_alerts   → metadata.remediation {owner, action, note}
```

```sql
-- on the leader: what the agent proposed, and what happened (last 7 days)
SELECT tool_name, status, count(*) FROM agent_action_proposals
WHERE inserted_at > now() - interval '7 days' GROUP BY 1, 2 ORDER BY 1, 2;
```

## `recycle_vm` as an agent action (B-1609)

An approved `recycle_vm` proposal (`tool_args: {project, server}`) stops ONE VM
through the operator's `FleetControl` path; the reconciler recreates it at the
unchanged `desired_version`. `OpsCenter.Maintenance.VmRecycle` refuses, with a
named reason in the proposal's `outcome`:

| refusal | meaning |
|---|---|
| `bare_metal_has_no_vm` | fusebox — no VM to recycle |
| `project_paused` | an operator hold; the reconciler would not recreate |
| `swap_in_flight` | an open SwapAttempt for the project |
| `{:ambiguous_placements_on_server, n}` | a composed project with several placements there — stop the right VM by name (`fusebox-ctl stop <vm>`) |
| `:no_healthy_peer` | no other replica with `health: ok` + a heartbeat ≤5 min — recycling would take the service fully down (single-homed projects always land here) |
| `:recycled_recently` | another recycle of the project executed within 30 min (fleet-wide) |

The rules routing to it: `schema_migrations_lagging` (only after the migrate
error's cause is fixed), `duplicate_observed_ip`, `sidecar_mount_mismatch`,
`app_degraded`.


### Operator `recycle_vm` continuity fence (B-1883)

The admin/MCP `recycle_vm` action (not just the fenced agent path) now refuses
to stop a **healthy** VM (health `:ok`, heartbeat ≤ 5 min) when the project has
an open swap anywhere, or when no other server has a healthy replica of the same
placement. The refusal names the swap / the missing peer. Unhealthy VMs (stale,
crash-looping, down) are never fenced — that recovery is unchanged. `force: true`
overrides, as a deliberate human decision. Origin: 2026-10-10, an MCP recycle of
other_app's serving server5 VM mid-rollout deadlocked the rolling gate
(`:await_rolling_peer`) against the HAProxy swing gate (`:await_peer_serving`).

## Graduation — auto-approval per action (B-1611)

| env on ops_center (`Project.config`) | effect |
|---|---|
| `AGENT_AUTO_APPROVE_MODE=shadow` (default) | every guarded, executable proposal gets `policy_result.auto_approve` = `{mode, verdict: would_approve, executed_30d, failed_30d}`. Status unchanged. |
| `AGENT_AUTO_APPROVE_MODE=authoritative` + `AGENT_AUTO_APPROVE_TOOLS=recycle_vm,...` | a guarded, executable proposal for a LISTED tool is created `approved` by `policy:auto-approve`. Unlisted tools still await a human. |
| `AGENT_AUTO_APPROVE_MODE=off` | nothing |

Forbidden and reconciler-owned tools (`deploy`, `repin_project`,
`pause_project`, `set_secret`, `ansible_apply`, …) are rejected before
graduation runs; listing them has no effect.

**To graduate a tool:** read its record (the SQL above, or any fresh
proposal's `policy_result.auto_approve`) and graduate only a tool with a run of
clean `executed` rows and no unexplained `failed` ones. Then
`set_config_key ops_center AGENT_AUTO_APPROVE_TOOLS <list>` (and `..._MODE
authoritative`). That is an `apply_config` restart of ops_center.

**To revoke:** remove the tool from the list (or set the mode back to
`shadow`). `dispatch_approved_action` re-checks the CURRENT config, so policy
approvals still pending for a de-listed tool are refused at dispatch
("not bound to a human approver").

## Troubleshooting

- **The agent never proposes for an `agent`-owned alert:** check the coding-agent service's
  sweep ran (`get_vm_logs coding_agent`, filter `remediations`), that
  `OPS_CENTER_TOKEN` is set on coding_agent, and that the alert carries
  `metadata.remediation` (alerts opened before B-1610 get it on their next
  re-evaluation tick).
- **A proposal was approved but dispatch failed:** read the proposal's
  `outcome`; a VmRecycle refusal is the fence doing its job — the table above
  says what to do instead.
