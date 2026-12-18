# Runbook — `tls_certificate_expiring`

**Rule:** `OpsCenter.Monitoring.Rules.TlsCertificateExpiring` (B-828)
**Tier:** notify. Warn at 21 days, critical at 7.

## What this is

Certificate expiry on the domains we terminate TLS for. Before B-828 **zero of
57 rules covered certificates**. Certbot renews on the compute hosts and
`chat-service-cert-sync.service` pushes chat.example.com into the chat-service VM — a
renewal mechanism and a distribution mechanism, with nothing verifying either.

The failure mode is silent right up to the moment every client fails at once.

## Why 21 days is the warning, not 30

**Certbot renews at 30 days remaining.** So a warning at 21 does not mean
"renewal is due" — it means renewal should already have happened and did not.
Treat it as a fault from the first alert, not a countdown. Critical at 7 is the
point where you intervene by hand rather than wait for the next attempt.

## Triage

1. **Which domain, and how long left?** Both are in the alert; you should not
   need to look them up.
2. **On the compute hosts:**
   ```
   systemctl status certbot.timer certbot.service
   certbot certificates            # per-domain expiry as certbot sees it
   journalctl -u certbot --since '7 days ago'
   ```
   A renewal that failed usually failed the HTTP-01 challenge — check `be_certbot`
   is UP in HAProxy and that `/.well-known/acme-challenge` routes to it.
3. **For `chat.example.com` specifically**, also check distribution:
   ```
   systemctl status chat-service-cert-sync.service
   ```
   The host certificate can renew perfectly and still not reach the VM. That
   service exists precisely because the VM has its own copy — a renewed host cert
   with a stale VM copy looks healthy from the host and fails for every XMPP
   client. (B-818 is the related "restarting the VM loses its config" trap.)
4. **Confirm what is actually served** rather than what certbot believes:
   ```
   echo | openssl s_client -servername <domain> -connect <domain>:443 2>/dev/null \
     | openssl x509 -noout -enddate -issuer
   ```

## "Expiry is UNKNOWN"

A distinct message, and it does NOT mean the certificate is bad — it means we
could not read it for over 26 hours (several consecutive 6-hourly checks). Treat
it as a monitoring failure first: DNS, firewall, or the domain no longer
resolving. A domain we cannot reach is not a domain that is fine, but it is also
not necessarily a certificate problem.

Note the deliberate asymmetry: if we know the expiry and it is comfortably
distant, a failed check stays **silent**. One blip while holding 60 days of
validity is not worth an alert.

## Where the data comes from

`CertExpiryCheck` (Oban, every 6h at :07) writes `CertificateStatus`, one row per
domain. The rule reads those rows and performs no I/O — a TLS handshake per
domain per minute to read a value that changes every ~60 days would be waste, and
would put network I/O on the tick B-447 has to bound.

The domain list is `PublicEndpointProbe.list_domains/0` — the same single answer
to "which domains do we serve" that the HTTPS probe uses. Do not derive a second
list here; that is the drift that cost nine days in B-664/B-833.

On a failed check the previous `not_after` is **retained**, so a transient
failure cannot erase what we knew.

## Not covered by this rule

Backup-archive age (the other half of B-828) and DNS/registrar expiry (B-829).
