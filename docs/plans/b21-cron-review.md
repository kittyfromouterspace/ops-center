# Plan: B-21 cron stack, post-merge review fixes

**Branch:** `fix/b21-cron-review` → `main`. **Ticket:** B-21. **Review:** ops-agent
and the ops-center session, after #108, #111 and #115 merged (main c60ac35).

## Findings and fixes

1. **A cron path with a query string is public at the edge.** `cron_deny_key/2`
   returns `nil` because `?` is not in the key's allowed set, and
   `cron_deny_pairs/0` drops `nil` entries silently.
   - Derive the key from the path with the query (and any fragment) stripped. The
     edge ACL already matches on HAProxy's `base` (host and path, no query), so
     the edge side needs no change.
   - Never drop silently: a non-public cron whose key can't be derived is logged
     at error level and listed on /drift as "not enforcing".
   - Fail closed: `set_cron` refuses a non-public cron whose path can't produce a
     deny key.
   - A failed read of the crons no longer becomes an empty map, which would wipe
     every live deny entry: the cron map sync is skipped and the error logged.
   - The runner still calls the path with its query.

2. **The edge rule needs the `haproxy` role from the new tag.** Add a
   `docs/upgrading.md` v1.1.35 note and the rollout step (run the role per edge,
   then check /drift shows the edge enforcing). Same note in `docs/crons.md`.

3. **`:econnreset` failover can run a job twice.** A reset can arrive after the app
   got the request. Fail over only on errors that prove the request never reached
   the app (`econnrefused`, `ehostunreach`, `enetunreach`, `nxdomain`) and on
   502/503. `econnreset`, `closed` and timeouts are final.

4. **(a) GDPR: response bodies in logs.** Up to 200 characters of the app's body go
   into the log line shipped to VictoriaLogs. Drop the body completely: runs keep
   the status code and the error class only.
   **(b) `/../` is not normalised at the edge.** The edge rule is defence in depth;
   the trigger secret is the real control. `set_cron` warns when a non-public cron
   has no `secret_env`, and `docs/crons.md` says to always set it.

## Tests (red first on c60ac35)

- deny key for `/api/cron/x?token=1` equals the key for `/api/cron/x`;
- `cron_deny_pairs` includes a query-string cron; an underivable key is logged at
  error level and reported as undeniable;
- `set_cron` refuses a non-public cron with an underivable path; warns on a
  non-public cron without `secret_env`;
- runner: `econnreset` on the first replica is final (one request only);
  `econnrefused` still fails over;
- runner: a success and a failure store no body, and the log line has no body text.
- mutation check per fix.
