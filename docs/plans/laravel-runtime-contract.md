# Laravel: logs, runtime and a reference shim that matches the host

## Problem

Found while onboarding the first Laravel tenant:

1. **Logs are lost.** The laravel profile sets `LOG_CHANNEL=syslog`, which
   is Laravel's *local* syslog; the guest runs no syslog daemon.
2. **The reference shim does not match the host.** Fusebox calls
   `/opt/app/bin/prestart` and `sh /opt/app/bin/migrate` as separate files;
   the shim implements them only as subcommands of `bin/<app>`. It starts
   fpm with the image's default pool (no `clear_env = no`), does not route
   processes through the runtime's `opscenter-runtime-exec` (so bundle
   secrets never reach them), runs no heartbeat/metrics, and runs
   `config:cache` in prestart, which writes every secret into
   `bootstrap/cache/config.php` and, under bundle delivery, caches a config
   without the bundle's values.
3. **The PHP runtime is documented as `composer require ops-center/runtime`**,
   which does not work (not on Packagist, package in a monorepo subfolder).
4. **The victorialogs role fails in `--check` on a host without rsyslog**:
   the install is simulated, then `lineinfile` finds no `/etc/rsyslog.conf`.

## Change

1. EnvBuilder: laravel gets `LOG_CHANNEL=opscenter`. The channel comes
   from `ops-center/runtime` >= 1.1.1 (UDP syslog to `SYSLOG_HOST`, the
   same path Elixir apps use).
2. `shim-examples/laravel.sh` rewritten, plus `laravel-prestart.sh` and
   `laravel-migrate.sh` to copy as `bin/prestart` / `bin/migrate`:
   - `daemon` re-enters itself (`services`) under
     `vendor/bin/opscenter-runtime-exec` when present: the bundle is
     fetched once and every child inherits it;
   - fpm with the project's `php-fpm.conf` (`clear_env = no`);
   - Horizon, scheduler, `opscenter:heartbeat`, `opscenter:metrics` in
     restart loops; `stop` ends them all;
   - prestart: `route:cache` and `view:cache`, no `config:cache`.
3. Docs: `profiles.md` (PHP runtime install as a Composer `vcs`
   repository from `kittyfromouterspace/opscenter-runtime-php`, logging,
   the exact host calls), `repositories.md`, `docs/upgrading.md`.
4. victorialogs role: the `/etc/rsyslog.conf` edit is skipped in check mode
   when rsyslog is not installed yet.

## Tests

- `env_builder_profile_test.exs`: laravel `LOG_CHANNEL` is `opscenter`.
- `test/infrastructure/laravel_shim_test.exs`: the shim and its helper
  files parse (`sh -n`); prestart/migrate helpers exec the shim; `daemon`
  goes through `opscenter-runtime-exec`; fpm uses `/opt/app/php-fpm.conf`;
  heartbeat and metrics run; no `config:cache`; `stop` ends every loop it
  starts.
- victorialogs: the rsyslog.conf edit carries the check-mode guard.
