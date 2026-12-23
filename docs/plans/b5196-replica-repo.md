# B-5196: Ops Center reads lag-tolerant data from the Postgres read replica

Every Ops Center query goes to the Patroni leader through PgBouncer
(`OpsCenter.Repo`, `OpsCenter.ControlPlaneRepo`). The platform already runs a
read-replica endpoint on every VM host (B-596: `pg-replica-proxy`, `:6433` on
the fc-bridge, Patroni `/read-only` within `pg_replica_proxy_max_lag`), and
EnvBuilder hands `REPLICA_DATABASE_URL` to a project with
`config["enable_read_replica"]`. Ops Center has no repo that uses it.

## Design

- `OpsCenter.ReplicaRepo`: an `Ecto.Repo` with `read_only: true` (no insert,
  update, delete or transaction functions exist on it). It has no migrations
  and is not in `ecto_repos`.
- `config/runtime.exs`: only when `REPLICA_DATABASE_URL` is set, configure it
  with that URL. `REPLICA_POOL_SIZE` defaults to 5, and it uses the same
  Postgrex types and socket options as `Repo`. Without the variable it is not
  configured and not started, so installs without the proxy behave as today.
- `OpsCenter.Application` starts it after `OpsCenter.Repo`, only when
  configured.
- `OpsCenter.ReadRepo`: the one entry point for replica reads. It has
  `query!/3`, `all/2` and `one/2`, and they go to the replica when it is
  running, else to `Repo`.
  - If a replica call fails with a connection error (`DBConnection.ConnectionError`,
    for example the proxy has no healthy member), it runs the same call on
    `Repo` and emits a fallback event. Query errors (bad SQL) are not retried.
  - Telemetry: `[:ops_center, :read_repo, :query]` with `%{count: 1}` and
    `%{repo: :replica | :primary}`, plus `[:ops_center, :read_repo, :fallback]`
    with the reason.
- Only explicitly chosen, lag-tolerant, read-only queries use `ReadRepo`. No
  global switch, and no Ash resource changes in this step. Never the
  reconciler, intents, claims, or a read that feeds a write.

## First reads moved

- `OpsCenter.ChangeFailure`: the change-failure-rate report (swap outcomes,
  artifact lineage, incidents). Its three raw SQL reads.
- `OpsCenter.StepTimings`: the step and gap statistics (`@step_stats_sql`,
  `@gap_stats_sql`). The inserts and the point lookups that feed writes stay on
  `Repo`.

A follow-up can move dashboards and the read-only MCP tools once this has run
on an install.

## Lag

The proxy drops a replica that is more than `pg_replica_proxy_max_lag`
(16MB by default) behind. Both reports aggregate hours to weeks of history, so
seconds of lag do not change them.

## Tests first

- Without replica config: `ReadRepo.repo/0` is `Repo`, and reads work in the
  sandbox (existing report tests keep passing unchanged).
- With a running `ReplicaRepo` (started in the test against the test database,
  outside the sandbox), `ReadRepo` routes to it and emits `repo: :replica`.
- `ReplicaRepo` has no write functions (`insert/2`, `update/2`, `delete/2`,
  `transaction/2` undefined).
- A replica connection error falls back to `Repo`, returns `Repo`'s result,
  and emits the fallback event.
- `ChangeFailure` and `StepTimings` statistics call `ReadRepo`, not `Repo`
  (source check, so a later edit does not silently move them back).

## Turning it on (install)

Set `enable_read_replica: true` on the ops_center project's config. EnvBuilder
then emits `REPLICA_DATABASE_URL`, and the next deploy starts the replica
repo.

Check on the install:
- the `[:ops_center, :read_repo, :query]` counts show `:replica`;
- no fallbacks;
- the reports render.

The Postgres replicas must accept the project user from the proxy's address.
That is the same pg_hba rule tenant apps with the opt-in need; if it is
missing, the fallback keeps the reports working, and the fallback event says
why.
