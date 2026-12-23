# HAProxy Down

**Symptom:** Public domains for a project are returning 5xx or timeouts at the edge. The VMs may be healthy internally but HAProxy is not routing to them.

## Likely Causes

1. **HAProxy service not running.** `haproxy.service` crashed or was not restarted after a config change.
2. **Backend missing from HAProxy config.** `HAProxyDeriver` failed to register the project's backend; HAProxy has no server to route to.
3. **TLS certificate expired.** HAProxy rejects HTTPS because the cert for the domain is past its validity.
4. **ACL mismatch.** The domain in the request doesn't match any `acl` rule in the HAProxy config.
5. **All backends down.** HAProxy marks every backend as `DOWN` because health checks fail.

## Diagnostic Commands

```bash
# 1. Is HAProxy running?
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "systemctl status haproxy"

# 2. HAProxy stats page
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "curl -s -u <stats-user>:<stats-password> http://localhost:8404/stats | grep <slug>"

# 3. Check the running config for the domain
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "grep -A5 '<domain>' /etc/haproxy/haproxy.cfg"

# 4. TLS cert validity
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "openssl x509 -in /etc/haproxy/certs/<domain>.pem -noout -dates"

# 5. Test from outside
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "curl -s -o /dev/null -w '%{http_code} %{time_total}s\n' --max-time 5 \
    -H 'Host: <domain>' http://localhost:80/health"
```

## Remediation

### Cause 1 — HAProxy not running

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "systemctl restart haproxy && systemctl status haproxy"
```

### Cause 2 — Backend missing

Force the `HAProxyDeriver` to re-sync:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "curl -X POST http://localhost:4000/admin/haproxy/force-sync"
```

Or restart the deriver GenServer from the LiveView (`/admin/system`).

### Cause 3 — TLS cert expired

Renew via Let's Encrypt or copy a new cert into place:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  "/usr/local/sbin/haproxy-reassemble"
```

### Cause 4 — ACL mismatch

Check `ProjectIntent.domains` vs the HAProxy config. If the domain was recently added, the deriver may not have picked it up yet. Verify deriver mode is `:authoritative`.

### Cause 5 — All backends down

This is actually "all replicas down" — see `all-replicas-down.md`. Fix the VMs; HAProxy will auto-recover when backends pass health checks.

## Escalation

If HAProxy itself is the problem and can't be fixed quickly, consider bypassing it for the affected domain by updating DNS to point directly at a healthy VM's IP (temporary, not recommended for production).

## CDN-cache caveat (B-255)

The server3 external prober is **cache-busting** (unique query string + `no-cache` headers) so a CDN (Cloudflare) can't serve a cached 200 over a down origin — the 2026-06-17 blog outage, where `blog.example.org` returned 467 cached 200s through an 8.5 h origin crash-loop and this alert never fired. If a domain still reads green here while its origin is suspected down, check `CF-Cache-Status` directly (`curl -sI "https://<domain>/?cb=$(date +%s)"`) and the in-VM `/health` (`AppHealthCritical`, B-247) — the latter is the authoritative origin signal, immune to both the host-pump `health: ok` mask and the CDN cache. A "Cache Everything + Ignore Query String" CF rule can still defeat query-busting; the config-independent fallback is an origin-direct probe (`curl --resolve`).
