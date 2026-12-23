# Boot tokens are committed before the VM asks for them (B-16)

## What happened

A recycled VM started on an install and then got "SecretsBundle: unknown
token" for about 90 s, followed by a backoff gap. The add-on was down for
about 4 minutes.

`Reconciler.Dispatch` holds a transaction-scoped advisory lock, so the whole
actuation runs inside one `Repo.transaction` (up to 180 s). That includes the
Fusebox `start_vm_for_version` RPC. `Secrets.issue_boot_token` inserts the
token row inside that transaction, so the row is invisible to every other
connection until the RPC returns and the transaction commits. The VM boots
during the RPC and presents its token. `consume_token` runs on another
connection, often another ops center node, and finds nothing.

Timeline on the install (UTC):

| Time | Event |
| --- | --- |
| 09:54:00 | Token issued inside the actuation transaction |
| 09:54:07 to 09:55:29 | Six "unknown token" fetches from the new VM |
| 09:55:30 | The RPC times out and the transaction commits |
| 09:57:29 | The VM's next retry, after its backoff, fetches the bundle |

Most deploys hit the same race but recover within seconds, because their RPC
returns quickly. A slow start pays the whole RPC plus a backoff step. If the
dispatch dies and the transaction rolls back, the VM holds a token whose row
never existed.

## Change

`Secrets.issue_boot_token/5` writes the row in its own transaction:

- when the caller is inside a transaction (`Repo.in_transaction?/0`), the
  insert runs in a separate process, which gets its own pool connection and
  commits immediately;
- outside a transaction, nothing changes.

The token is a credential for a VM that is already being started, so it must
exist independently of whether the actuation's bookkeeping commits. An unused
row expires (300 s TTL), and the refresher only touches VMs Fusebox reports
present.

Config `boot_token_own_transaction` (default `true`), set to `false` in
`config/test.exs`. Under the SQL sandbox every process shares one connection,
so a second process would wait for the caller's transaction and deadlock.

The separate process is started with `Task.Supervisor.async_nolink` on
`OpsCenter.TaskSupervisor` and waited for with `Task.yield` (30 s), then
`Task.shutdown`. The caller is the reconciler Loop, which does not trap exits,
so a linked task that crashed would kill it. A crash comes back as
`{:error, {:boot_token_insert, reason}}`, a timeout as `{:error, :timeout}`, and
a slow insert is stopped instead of landing late.

`Repo.in_transaction?/0` checks the current dynamic repo, so it sees the
dispatch transaction on the control-plane pool. Each dispatch briefly holds a
second control-plane connection: at most 2 of the 5 per node for the Loop,
plus ShadowRun.

Not done here: moving the actuator call out of the lock transaction
(B-1462 steps 1.4/1.5). That is the broader fix, and it changes the locking
model.

## Tests first

- `Secrets.outside_transaction/2` inside a `Repo.transaction`, enabled: the
  function runs in another process, which is not in a transaction.
- Outside a transaction, or disabled: it runs inline in the caller.
- A raise inside returns an error and the caller stays alive; a timeout
  returns `{:error, :timeout}` and stops the worker.
- `issue_boot_token/5` writes through it. The test config keeps the existing
  behaviour.
