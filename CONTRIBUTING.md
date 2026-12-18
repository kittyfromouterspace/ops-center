# Contributing

Thanks for helping improve OpsCenter.

## Getting started

See [docs/development.md](docs/development.md) for local setup. In short:
install the toolchain from `.tool-versions`, start PostgreSQL, then

```sh
mix setup
mix test
```

## Before you open a pull request

- Run the quality gate: `scripts/quality.sh precommit` while iterating and
  `scripts/quality.sh gate` before pushing. There is no hosted CI: the
  gate on your machine is the check, and maintainers re-run it locally.
- Write or update a failing test first for behaviour changes, and always for
  anything under `risk_paths` in `.opscenter/repo.json`.
- Keep the change focused; describe what and why in the PR.
- Follow the conventions in [AGENTS.md](AGENTS.md) (also read by coding
  agents) and the contracts in [docs/playbook/](docs/playbook/README.md).

## Test data

Use documentation addresses (`192.0.2.0/24`, `198.51.100.0/24`,
`203.0.113.0/24`), `example.com`/`example.org` domains and invented names.
Never include real hosts, secrets, tenant data or personal data in code,
tests, docs or commit messages.

## Reporting security issues

See [SECURITY.md](SECURITY.md) — please do not use public issues.
