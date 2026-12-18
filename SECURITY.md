# Security policy

## Reporting a vulnerability

Please **do not open a public issue** for security problems.

Report privately through GitHub's private vulnerability reporting: open the
repository's **Security** tab and choose **Report a vulnerability**. Include
the affected version or commit, a description of the impact, and steps to
reproduce. We aim to acknowledge reports within a few working days and will
keep you updated while a fix is prepared. Please give us a reasonable time to
release a fix before public disclosure.

## Scope

This repository (the control plane) and its Ansible roles. Issues in the
sibling repos (`ops-center-builder`, `ops-center-host`, `opscenter-runtime`,
`ops-center-ui`) should be reported on those repositories.

## Hardening notes for operators

- Never commit secrets, real host addresses or tenant data; keep your
  inventory, vault and deployment config in your private fork of
  `ops-center-mgmt`.
- Run production with debug off, HTTPS only, and the admin surfaces behind
  authentication and (where configured) TOTP.
- Security-relevant code paths are listed under `risk_paths` in
  `.opscenter/repo.json`; changes there require a failing test first.
