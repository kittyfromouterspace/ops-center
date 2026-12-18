# Build Step Failures

**Symptom:** Build step failure rate exceeds threshold (burn rate > 6× over 30 min for a project).

## Likely Causes

- Compile error in the project's latest commit
- ops_center_runtime dependency mismatch (sha pin outdated)
- Build VM resource exhaustion (disk full, OOM)
- Missing system package or toolchain issue
- Test failure in the project's test suite

## Diagnostic Commands

```bash
# Check Build VM status
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 'fusebox-ctl list | grep build-agent'

# Tail build_agent logs
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  'journalctl -u fusebox-vm-build-agent -n 100 --no-pager | grep -iE "build|compile|error|fail"'

# Check recent build queue items from ops_center
rpc "OpsCenter.Domain.BuildQueue |> Ash.Query.sort(inserted_at: :desc) |> Ash.Query.limit(5) |> Ash.read(authorize?: false)"

# Check build VM disk
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  'fusebox-ctl ssh build-agent "df -h /build"'

# Inspect the project's build status in OpsCenter
curl -s https://ops-center.example.com/api/internal/artifacts?limit=5 | jq .
```

## Remediation

1. **If build VM is down:** `systemctl restart fusebox-vm-build-agent` on server1.
2. **If ops_center_runtime pin is stale:** Update the sha in the project's `mix.exs`.
3. **If disk is full:** Free space on the build VM or clean `_build` cache.
4. **If compile fails:** Inspect the failing commit and fix the compilation error.

## Escalation

If build failures persist for > 30 minutes: page the maintainer. Deploys for the affected project are blocked.
