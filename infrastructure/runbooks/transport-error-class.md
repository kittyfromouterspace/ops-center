# Transport Error Class

**Symptom:** A service is logging one class of transport or OS error (`nxdomain`, `econnrefused`, `econnreset`, `ehostunreach`, `etimedout`, `enospc`, `eacces`, `closed`), at warning or error level, on one or more replicas. The finding names the class, the line count and the replicas (`hosts`).

This rule reads **warning**-level lines too. A failure an app treats as "retryable" can be total and permanent while logging only warnings (2026-11-04: third_app resolved no hostname for 3 days 19 hours, B-2497).

## Read the finding first

- `replicas` / `hosts`: one replica points at that VM or its host. **Every** replica of a project points at the image, config or something the replicas share.
- `levels`: warnings only means the app is retrying silently. Check what it was trying to do.
- In `/monitoring` the correlator groups the same class across replicas or projects into one **shared_symptom** situation.

## By class

### nxdomain (DNS)

1. Test **as the app, not as root**. Root in the guest can resolve while the app user cannot.
   ```bash
   # inside the VM (ssh with the fusebox exec_key):
   stat -c %A /etc/resolv.conf            # must be -rw-r--r--
   /opt/app/bin/<app> rpc ':inet_db.res_option(:nameservers) |> IO.inspect()'   # [] = the BEAM has no DNS
   ```
2. If the file is `-rwx------`, that's B-2497. Fix it with `chmod 0644 /etc/resolv.conf` (no restart needed), and make sure fusebox has the init fix.
3. Only then check the host resolver: `resolvectl statistics` on the host (failure responses, timeouts).

### enospc

Find the full filesystem in the VM (`df -h`; the scratch sidecar is `/mnt/scratch`). On a host, `df -h` plus the ZFS reservation check (see `host-services.md`).

### econnrefused / ehostunreach / etimedout / econnreset / closed

The target named in the evidence lines is down or unreachable. Check its VM, the HAProxy backend (`show servers state`) and the WireGuard path. For `closed` on Postgrex, check PgBouncer and Patroni.

### gateway_timeout

An upstream answered 502 / 503 / 504: usually a provider's backend (object storage, an external API), not our network. On 2026-11-05 the hosting provider region-a object storage returned `504 Gateway Timeout` after ~60 s on every GET of example_app's DE bucket for ~15 hours, while the region endpoint answered in milliseconds and the region-b bucket stayed healthy. Check the provider's status page. Compare a sibling bucket or region (same credentials, different backend). If only one provider backend is affected, pause the project's heavy lanes rather than restarting anything of ours.

### eacces

A file or socket the app user can't read or write. Compare the mode and owner with what the app runs as (`id app`; apps run as `app`, B-367).

## Escalation

If every replica of a user-facing project shows the class for more than 2 hours, the situation scores at least P2 (scorer `persistence` factor). Treat it as an outage, even if the app still answers health checks.
