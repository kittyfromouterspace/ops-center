# Cloudflare Edge Ranges Refresh

## Symptom

A `cloudflare_ranges_refresh` alert, at **notify** tier. It is raised by
`OpsCenter.Jobs.CloudflareRangesRefresh` (every 6 h), which keeps
`/etc/haproxy/cloudflare-ips.lst` and HAProxy's in-memory copy of it equal to
Cloudflare's published ranges (B-2203). `ft_https` deletes `CF-Connecting-IP`
unless the TCP peer is in that list (B-2176). Since B-3225 the haproxy access
log also carries the sanitised header as `cf=<ip>` at the end of the line; the
edge scanner keys on it instead of the TCP peer, so a Cloudflare range is never
reported as the source of a scan. If the header is missing on a CF peer the
finding is labelled `via_cloudflare_unknown_client` instead of naming a
`source_ip` — check this runbook first when that label appears, because it
means the ACL and the header sanitising step disagree.

The alert's metadata `outcome` says which case this is:

- `applied` (info): a host's list was updated. The message names what was added
  and removed. Nothing to do. It ages out after 13 h.
- `refused` (warning): Cloudflare's list would remove more ranges than one run
  may (max(2, 25%) of the list in force). Nothing was changed on that host.
- `failed` (warning): a step on the host failed; `step` names it. The next run
  retries.
- `upstream_refused` (warning): the published list could not be fetched or
  failed validation (not `success`, an entry that is not a CIDR, a prefix
  broader than IPv4 /8 or IPv6 /16, fewer than 5 IPv4 or 3 IPv6 ranges, more
  than 100 in total). No host was touched.
- `no_host_in_scope` (warning): no connected HAProxy has the list loaded.

Refusals and failures are re-raised every run, so the alert stays open until a
run succeeds, then ages out.

## Likely Causes

- **refused:** Cloudflare retired several ranges at once, or the API returned
  a partial list that still passed validation.
- **failed at `write_file`:** the file is not fusebox-owned (a host that has not
  had the B-2203 role change applied), or fusebox's path fence changed.
- **failed at `add` / `commit` / `verify`:** HAProxy rejected an entry, or the
  runtime socket is down (see `haproxy-down.md`).
- **upstream_refused:** api.cloudflare.com unreachable from the control plane,
  or a malformed response.
- **no_host_in_scope:** the list file was renamed in the haproxy role (the job
  finds it by its basename `cloudflare-ips.lst` in `show acl`), or no serving
  host is connected.

## Diagnostic Commands

```bash
# What Cloudflare publishes now.
curl -s https://api.cloudflare.com/client/v4/ips | jq '.result | {ipv4_cidrs, ipv6_cidrs}'

# On a serving host (server4 / server5): the file, and what HAProxy enforces.
cat /etc/haproxy/cloudflare-ips.lst
ls -l /etc/haproxy/cloudflare-ips.lst          # expect fusebox:fusebox
echo "show acl" | nc -U /var/run/haproxy.sock | grep cloudflare-ips
echo "show acl /etc/haproxy/cloudflare-ips.lst" | nc -U /var/run/haproxy.sock

# The job's own log lines, one per host per run.
# get_logs(project: "ops_center", filter: "_msg:~\"CloudflareRangesRefresh\"")
```

## Remediation

1. **applied:** nothing. Optionally compare the alert's added/removed ranges
   with https://www.cloudflare.com/ips/.
2. **refused:** confirm on https://www.cloudflare.com/ips/ that the ranges
   really were retired. Then apply the published list by hand on each serving
   host. The job's own swap is atomic and needs no reload:

   ```bash
   S=/var/run/haproxy.sock; F=/etc/haproxy/cloudflare-ips.lst
   curl -s https://api.cloudflare.com/client/v4/ips \
     | jq -r '.result.ipv4_cidrs[], .result.ipv6_cidrs[]' > /tmp/cf.new
   v=$(echo "prepare acl $F" | nc -U $S | grep -oE '[0-9]+$')
   while read c; do echo "add acl @$v $F $c" | nc -U $S; done < /tmp/cf.new
   echo "commit acl @$v $F" | nc -U $S
   install -o fusebox -g fusebox -m 0644 /tmp/cf.new $F
   ```

   The next run then reports the host as current.
3. **failed at `write_file`:** re-run the role on that host:
   `ansible-playbook -i inventories/production playbooks/site.yml --limit <host> --tags haproxy`.
4. **upstream_refused / no_host_in_scope:** fix reachability or the role.
   Until then the hosts keep the list they have, which is safe; only new
   Cloudflare ranges are affected.

## Escalation

A host that keeps a stale list strips `CF-Connecting-IP` from real users behind
any range it lacks. example_app then rate-limits all of them as one client
(sign-in, magic link, public search). If users report 429s and a `refused` or
`failed` alert is open, apply the list by hand (step 2) rather than waiting.
