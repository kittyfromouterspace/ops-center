# Env build failing (a deploy keeps the OLD env file)

**Symptom:** alert `env_build_failing` for `<slug>` — "env build fails: …" or
(ops_center only) "env has NO DATABASE_URL".

When `EnvBuilder.build/3` raises, `Actuators.Fusebox` logs
`env_content failed project=<slug>` and hands fusebox `env_content: nil`, which
keeps the existing `/etc/firecracker/<slug>.env`. The VM boots, reports
converged, and runs on stale config: new bindings, cluster identity and config
keys never arrive. ops_center ran this way 2026-09-10 → 09-27 (B-1613): its
replicas never clustered and every log query saw half the fleet.

## Diagnose

```bash
# When was the env last written? (a date far behind the last deploy = frozen)
ssh -p 22 root@<host> "stat -c %y /etc/firecracker/<slug>.env"

# The failing key is in the alert message and in the reconciler log:
#   Actuators.Fusebox env_content failed project=<slug> ... reason=...
```

`non-binary env pair … "<KEY>" => :error` means the binding's secret no longer
decrypts (Cloak returns `{:ok, :error}` on a failed auth tag — usually a secret
written under a retired key). `get_env <slug>` shows the binding and its secret.

## Fix — pause, fix, diff, resume

A frozen env hides every change made since it froze; the first successful write
lands them all at once. Never let that happen blind.

1. `pause_project <slug>` (the reconciler stops acting).
2. Fix the cause: `remove_binding` for a dead binding, or re-set the secret.
3. Diff the would-be env against the running one inside the VM (build it with
   `EnvBuilder.build/3` via `bin/<app> rpc` and compare key sets; print values
   only for non-secret keys). Anything unexpected — especially a key that
   DISAPPEARS (`DATABASE_URL`!) — stop and fix before resuming.
4. `resume_project <slug>`; watch the env file mtime move and the edge stay up.

**ops_center specifically:** it is the sealed-bundle ISSUER and fetches no
bundle. Since B-1613 `EnvBuilder` writes ops_center's `:bundle` bindings to disk;
before that, a `:bundle` `DB_PASSWORD` meant no `DATABASE_URL` and a
control-plane that cannot boot.
