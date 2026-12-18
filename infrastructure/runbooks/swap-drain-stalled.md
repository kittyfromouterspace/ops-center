# Runbook: swap drain stalled (outgoing VM held waiting for drain_safe)

**Alert:** `swap_drain_stalled` · **Rule:** `OpsCenter.Monitoring.Rules.SwapDrainStalled` · **Tier:** notify · **B-877**

A swap has started the new VM, moved traffic to it, and is now **holding the old
VM alive** waiting for it to report `drain_safe`. Both VMs are running.

This is not a failure. `rollout_strategy: :drain_when_idle` does this on purpose
so an in-flight job finishes instead of being killed. The alert exists because
the hold is otherwise invisible and can last an hour.

## Why you can't see it any other way

`deployment_status` reports `converged: true` as soon as the **new** VM
heartbeats at the desired version. That is truthful about the *version* and says
nothing about the second VM still running underneath. On 2026-08-02 three
example_app placements held old VMs for minutes and it was found only by running
`fusebox-ctl list` by hand while chasing an unrelated problem.

## Confirm

```sh
fusebox-ctl list | grep <slug>
```

Two entries for one placement — `<slug>-<placement>-<old>` and
`<slug>-<placement>-<new>` — is the hold.

The reconciler's own view:

```
ops-center MCP: deployment_status        # will say converged — expected, see above
```

Decision rows show the phase directly (`:swap_wait_idle` is the DECISION;
the stored phase stays `:swap_drain` throughout).

## Decide

**Is the guest legitimately busy?** Then let it finish. That is the strategy
working. The reconciler force-reaps at `max_drain_seconds` (default 3600s) and
the alert escalates to critical at 75% of that.

**Does the placement ever go idle?** A continuous indexer / DuckDB compute
placement may never set `drain_safe`. For it, `drain_when_idle` degrades to
"hold the full hour, then force-reap and interrupt the job anyway" — the worst of
both. That is a configuration problem, not an incident: either give the project a
`max_drain_seconds` override, or take it off `drain_when_idle`.

**Is it holding a sidecar zvol?** Check whether the placement has a
`sidecar_path`. Before B-872 this was how the ingest and compute scratch volumes
got corrupted — two VMs mounting one ext4 for the length of the hold. B-872's fix
makes sidecar placements stop-first so they never enter the drain window with two
VMs, but if you see a sidecar placement holding, that fix is not in effect on
this control plane and the volume is at risk **now**. See
`sidecar-volume-corrupt.md`.

## End the hold by hand

```sh
# Stop the OLD VM by name.
fusebox-ctl list | grep <slug>
fusebox-ctl stop <slug>-<placement>-<old-hash>
```

**Do not use `recycle_vm`.** It takes `(project, server)` and cannot target one
of two co-located placements — on server4, example_app runs `default` and `ingest`
together, so it may stop the wrong one.

Stopping the old VM lets the swap complete on the next tick.

## Cost of ignoring it

Each held VM keeps its full memory allocation — example_app placements are
16-32 GB. Three simultaneous holds is ~50 GB on a host. Doubled VMs during swaps
have already caused host-global OOM on this fleet (2026-06-22).

## Related

- **B-877** — this hold, and the visibility gap
- **B-872** — the sidecar co-mount it used to amplify
- `infrastructure/runbooks/sidecar-volume-corrupt.md`
