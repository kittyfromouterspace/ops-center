# B-51: config-only applies skip bin/migrate unless the database settings changed

Every `apply_config` restarts the app with `bin/migrate` (and `prestart`) on:
the config path never passed `:run_migrations`, so the host defaulted to true.
A config-only change keeps the running version, whose schema is migrated
already. On a production installation that is a wasted migrate per replica per config change,
inside the single-threaded reconciler loop.

- Core `config_opts/4` adds `config_migrate_opts/0`: `run_migrations: false`
  and `migrate_if_env_changed: ["DATABASE_", "DB_", "MYSQL_", "MARIADB_",
  "POSTGRES_", "PG"]`. The control plane decides the policy.
- Host (ops-center-host, same ticket): `apply_config` compares the previous
  env file with the new content on those keys and migrates when any differ
  or when there was no readable previous env. Forwarding to the restart is
  B-5299's `DefaultAdapter.restart_opts/1`.
- Older hosts ignore the new option and migrate, as today.
