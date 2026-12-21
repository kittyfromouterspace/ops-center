# B-5085: Redis host service, real per-project users

## Problem

The Redis host service (B-4732) gives one ACL user per project, but:

1. **Nothing checks who connects.**
   - Guests get `REDIS_PASSWORD` and no `REDIS_USERNAME`. Laravel, Predis and ioredis then send `AUTH <password>`, which logs in as `default`.
   - `default` is `on nopass`, so any password works, and so does no password at all (`--protected-mode no`).
   - Every guest on the bridge can read every other project's keys: sessions, queues, cache.
2. **Admin calls never reach the replica.** `REDIS_HOSTS_JSON` points at the HAProxy frontend. On the replica host that frontend forwards to the primary, so "apply the user on every host" writes to the primary twice. After a promotion the new primary has no project users.
3. **Users vanish on restart.** There is no `aclfile` and no `ACL SAVE`. A restart forgets every user made at runtime.
4. **Redis provisioning only runs for MariaDB projects.** `ProvisionWorker.provision_databases/1` calls the provisioner only when the DB engine is MariaDB. A Laravel app on PostgreSQL gets no Redis user.

## Design

### Role (`infrastructure/roles/redis`)

**`redis.conf` template**, mounted read-only:
- mode 0640, owner root, group 1000 (the image's `redis` group);
- `bind`, `port`, `protected-mode no` (protected mode would refuse every non-loopback client while `default` is open), `aclfile /data/users.acl`, AOF settings, `maxmemory`;
- on the replica: `replicaof`, `masteruser opscenter-repl` and `masterauth`.

The container no longer gets its settings as command-line flags. That keeps the replication password out of the process list.

**`users.acl`**, created empty only if missing:
- Redis needs the file to exist when it starts;
- Ansible never overwrites it, because the file holds the project users OpsCenter adds at runtime.

**Bootstrap**, run after start on every host. It is idempotent and feeds `redis-cli` over stdin, so no password appears in a process list:
- `opscenter-admin`: `on`, sha256 hash, `~* &* +@all`. OpsCenter uses it for ACL and INFO.
- `opscenter-repl`: `on`, sha256 hash, `+psync +replconf +ping`. The replica logs in to the primary with it.
- `default off`
- `ACL SAVE`

The bootstrap first tries to authenticate as `opscenter-admin`. On a fresh or upgraded instance that fails, so it falls back to the still-open `default` user.

**Vault variables:** `vault_redis_admin_password` and `vault_redis_replication_password`. Both tasks run with `no_log`.

**Kill switch:** `redis_acl_enforce` (default `true`). Set it to `false` and `default` stays on. That keeps an install whose guests are not yet re-provisioned working during the upgrade.

### OpsCenter

**`RedisAdmin`:**
- logs in as `opscenter-admin` when `:redis_admin_password` is set (from the `REDIS_ADMIN_PASSWORD` env, a bound secret on the platform project);
- runs `ACL SAVE` after SETUSER and DELUSER. "No ACL file configured" counts as success with a warning, so an older role keeps working.
- `REDIS_HOSTS_JSON` must now give each host's **direct** container port, not the HAProxy frontend. nftables already allows the bridge and mesh to reach the direct port (`nftables_redis_direct_port`).

**`EnvBuilder`:** sets `REDIS_USERNAME=<slug>` for every stack that uses Redis.

**`ProvisionWorker`:** provisions Redis for stacks that use Redis whatever their database engine. MariaDB provisioning stays tied to the MariaDB engine.

## Upgrade order for an existing install

1. Deploy the release.
2. Re-run provisioning for existing projects that use Redis, so each gets `REDIS_USERNAME` and a saved user on both hosts.
3. Run the role. This adds `aclfile` and the users and switches `default` off.

An install that cannot re-provision yet runs the role with `redis_acl_enforce: false`.

## Tests

- **`RedisAdmin`, with a fake server:**
  - sends AUTH when a password is configured;
  - sends `ACL SAVE` after SETUSER and DELUSER;
  - counts the "no ACL file" reply as success.
- **`EnvBuilder`:** `REDIS_USERNAME` for laravel, nextjs, flask and php_plain; none for elixir.
- **`ProvisionWorker` / provisioner:** a Laravel project on PostgreSQL gets a Redis user and no MariaDB call.
- **Role:** an `external_containers` integration test starts redis:7 with the rendered config. It checks that `default` is refused, that a project user survives a restart, and that the replica syncs with the replication user.
