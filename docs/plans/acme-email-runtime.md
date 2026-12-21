# Runtime certificates use the installation's ACME email

## Problem
A domain added at runtime (`IssueCertificate` → `CertIssuer` → `Fusebox.Certbot`)
runs certbot through a sudo rule that pins every flag, including `--email`. The
rule comes from Ansible (`haproxy_acme_email`). The control plane passes
`OpsCenter.Site.acme_email/0`, but nothing ever sets `:acme_email`: runtime.exs
does not read it. So it sends the placeholder `admin@example.org`, and on every
install that set a real `haproxy_acme_email` sudo refuses (`{:sudo_denied, ""}`).
Even an install on defaults fails: the Site default (`example.org`) differs from
the sudoers and haproxy default (`example.com`).

## Change
1. `config/runtime.exs` reads `ACME_EMAIL` and `ACME_HTTP01_PORT`.
2. `ops-center.env.j2` writes both from `haproxy_acme_email` / `haproxy_acme_http01_port`.
3. `Bootstrap` carries both into the `ops_center` project config, so EnvBuilder
   keeps delivering them after adoption.
4. `OpsCenter.Site` defaults to `admin@example.com`, the same placeholder as the
   haproxy role and the sudoers template.

## Existing installs
Set `ACME_EMAIL` (and `ACME_HTTP01_PORT` if not 8888) on the `ops_center`
project to the inventory's `haproxy_acme_email`, then apply the config. Until
then runtime certificates keep failing with `sudo_denied`. See docs/upgrading.md.

## Tests
- Contract: the placeholder email and port agree across Site, CertIssuer, the
  haproxy role defaults and the sudoers template; runtime.exs reads both vars;
  the env template writes both.
- Adoption: `ACME_EMAIL` moves into project config and reaches the built env.
