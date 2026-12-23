# Secret rotation: rotate one class at a time (B-3077)

An alert of type `secret_rotation_due` is the standing dashboard report: a
project runs on bound secrets (active `ContainerBinding`s) whose `updated_at`
is more than 180 days old. Old is not broken. The report exists so rotation
stays routine instead of happening once a year after a leak.

Every rotation below follows the same rules:

- **Values never enter a transcript, argv, or a log.** Generate them inside the
  ops_center VM (`:crypto.strong_rand_bytes/1` in an `rpc` script) or in a file
  that is shredded afterwards. `set_secret` over MCP takes no value on purpose.
- **A `set_secret` restarts every project bound to that secret.** The config
  hash fingerprints a secret as `id + updated_at`, so the reconciler schedules
  `apply_config` for each bound project. For ops_center itself that is a
  control-plane swap: batch the changes for one class into one script.
- **Never pass through a half-written state.** Where old and new must both work
  for a while (webhooks, Cloak), the value carries both, in one write.

**Symptom**

`secret_rotation_due` on the dashboard, one finding per project:
`<project>: N bound secret(s) not rotated in 180+ days (oldest D days): VARS`.
Or: a secret leaked (logs, a transcript, a crash reason) and must be rotated now.

**Likely Causes**

- Nobody rotated: most fleet secrets were created at onboarding (2026-03 to
  2026-06) and never touched again.
- A leak. Rotate that secret first, then look for the cause (B-1452's RPC crash
  reasons leaked the ops_center bundle on 2026-11-24).

**Diagnostic Commands**

Run inside the ops_center VM (recipe: memory `project-vm-eval-access-recipe`,
stage the `.exs` as `app:app`, run with `/opt/app/bin/ops_center rpc
"Code.eval_file(\"/tmp/x.exs\")"`):

    # age and bindings of every secret (prints names and dates, never values)
    alias OpsCenter.Domain.{Secret, ContainerBinding}
    for s <- Ash.read!(Secret, authorize?: false), do:
      IO.puts("#{s.service}/#{s.key} #{s.updated_at}")

    # which Cloak key each ciphertext is under
    OpsCenter.Release.reencrypt_vault()        # dry run: counts per tag

Over MCP: `get_env(project)` shows every binding with its fingerprint date.

**Remediation**

Rotate by class, least risky first. Measured on 2026-11-25 for ops_center.

1. **Retire dead secrets.** Destroy the `ContainerBinding` of an env var no code
   reads (2026-11-25: `FC_HOST_SERVER1`, `FC_HOST_SERVER2`, `PEER_SERVER_IP`,
   `HOST_DAEMON_TOKEN` on ops_center). Keep the `Secret` row for 30 days with
   `RETIRED <date>` in its description, then delete it.

2. **Signing secrets** (`SECRET_KEY_BASE`, `TOKEN_SIGNING_SECRET`,
   `OAUTH2_SIGNING_SECRET`). Set all three in one script, each
   `:crypto.strong_rand_bytes(64) |> Base.encode64()`. Effect: every browser
   session, user JWT, magic link and OAuth access token becomes invalid, so
   people sign in again. API keys (`opscenter_…`, used by MCP clients and the
   agents) are stored as hashes and are NOT affected.

3. **GitHub webhook secret** (`ops_center/github_webhook_secret`, env
   `GITHUB_WEBHOOK_SECRET`). The plug accepts a comma-separated list.
   1. Set the secret to `NEW,OLD` and let ops_center swap.
   2. Point every hook at ops_center to `NEW`:
      `gh api repos/<owner>/<repo>/hooks` lists them; `gh api -X PATCH
      repos/<owner>/<repo>/hooks/<id> --input <json file with config.secret>`.
      Repos with a per-project `<slug>/github_webhook_secret` are verified
      against that one instead; rotate those the same way, one repo at a time.
   3. Confirm a push lands (`/api/webhooks/github` 2xx in the ops_center logs),
      then set the secret to `NEW` alone.

4. **Cloak key** (`CLOAK_KEY` → `CLOAK_KEYS`, see `OpsCenter.Vault.Keyring`). Four
   writes of one value, each a control-plane swap:
   1. `CLOAK_KEYS=V1:<old>,V2:<new>`: old stays default; every replica learns
      the new key.
   2. `CLOAK_KEYS=V2:<new>,V1:<old>`: new becomes default. A replica still on
      step 1 can already read what the new one writes.
   3. `OpsCenter.Release.reencrypt_vault(dry_run: false)`: rewrites every V1
      ciphertext (secrets, capability grants, boot-token bundles) without
      touching `updated_at`, so nothing restarts.
   4. When the dry run reports zero `AES.GCM.V1` rows: `CLOAK_KEYS=V2:<new>`.
      Destroy the `CLOAK_KEY` binding. The next rotation is V3, and so on.
   5. **Update the disaster-recovery copy** in the same hour: `vault_cloak_keys`
      in `infrastructure/group_vars/vault.yml` (read the live value from
      `/etc/app.env` inside an ops_center VM into a 0600 file, then
      `ansible-vault decrypt`, edit, `encrypt`, and shred the plaintext). The
      database holds the keyring only encrypted under itself, so without this
      copy, losing both ops_center VMs makes every secret unrecoverable. The
      bootstrap templates (`ops-center.env.j2`, `ops_center_local_deploy`,
      `deploy-release.yml`, `self-deploy.yml`) render `CLOAK_KEYS` from it.
   6. **Keep each retired key for as long as backups encrypted under it exist.**
      A DB dump carries the ciphertexts, so restoring one needs the key that was
      default when it was taken. Tarsnap keeps monthly archives for 12 months, so
      a retired key stays in the Ansible vault (`vault_cloak_key_retired_<label>`)
      for 12 months after its retirement. To restore an old dump, put that key
      back into `CLOAK_KEYS` as a non-default entry and run `reencrypt_vault`.
      2026-11-25: V1 retired, kept until 2027-11-25. V2 (burned, default only
      19:07-19:28Z) is in no nightly dump, but the `premigrate-ops_center-*` ZFS
      snapshot cut by the ~19:22Z deploy (#392) may hold about 42 rows under it,
      and the V2 key is not kept. Do not roll ops_center back to that snapshot:
      those rows would be unreadable. It ages out after 10 newer ops_center
      deploys. Also take the pre-migrate snapshots into account next time: rotate
      the default key between deploys, not across one.

   Generate the new key and build the keyring inside the VM, reading the old
   key from `ops_center/cloak_key`. Never set step 2 before step 1 is live on
   every replica, or a replica on the old keyring cannot read new writes.
   Check a replica's live ciphers with `:sys.get_state(OpsCenter.Vault)[:ciphers]`
   (names and tags only); `Application.get_env` does not show what `init/1` built.

   **Never let a crypto exception reach your terminal or a log.** `:crypto`
   raises with its call arguments, and those include the key. On 2026-11-25 the
   first `reencrypt_vault` run crashed on a row that decrypted to Cloak's
   `{:ok, :error}` (a row written under another key with the same tag) and printed
   the new V2 key to the rpc caller. Since #392, `Reencrypt` counts such rows as
   `failed` and rescues everything. A key that was printed anywhere is burned:
   add the next label (`V3`) and run steps 1-4 again.

   `failed` rows are ones no key in the ring can read. On 2026-11-25 there was one,
   `deploy_keys/who_there` (unbound, written 2026-04-05 under a key that predates
   `ops_center/cloak_key`). Its content was already unrecoverable. It is the only
   V1 row allowed to remain when you drop V1 at step 4.

5. **Not routine, needs its own window:**
   - `INTERNAL_API_TOKEN`: every guest without a grant and every host service
     (fusebox `OPS_CENTER_INTERNAL_TOKEN`, db-backup, sandbox guard, guest-path
     canary, external monitor, host-facts reporter; Ansible vault
     `vault_internal_api_token`) holds a copy. Rotate through a switchover,
     never in one step:
     1. In one rpc script inside the ops_center VM: copy the current value to
        `ops_center/internal_api_token_previous` and bind it to ops_center as
        `INTERNAL_API_TOKEN_PREVIOUS`, then set `ops_center/internal_api_token`
        (and any project secret holding the same value) to a new random value.
        ops_center restarts accepting both; guests get the new value with
        their env. The config hash fingerprints a secret by `id + updated_at`,
        so a project whose env was built before ops_center restarted needs its
        secret re-set (same value) to pick the new one up.
     2. Write the new value into the vault from a mode-600 file that is
        shredded afterwards, and run the playbooks for the host services.
        Search the hosts for the OLD value by hash, under every key name, not
        only `INTERNAL_API_TOKEN`.
     3. When `/api/internal` shows no 401 from fleet addresses, destroy the
        `INTERNAL_API_TOKEN_PREVIOUS` binding and its secret, and watch for 401s.
     The public edge serves `/api/internal` to fleet addresses only
     (`haproxy_internal_api_fleet_only`), so a leaked value is not usable from
     outside in the meantime.
   - `DB_PASSWORD`: `ALTER ROLE` on the Patroni leader + PgBouncer `userlist`
     + the secret, in that order. Schedule it with the database work.
   - `GITHUB_CLIENT_SECRET`, `POSTMARK_SERVER_TOKEN`, `BREVO_API_KEY`: issued
     by the vendor UI (GitHub OAuth app settings, Postmark server tokens, Brevo
     SMTP & API keys). An operator generates the new value; set it with the
     staged-file recipe, then revoke the old key in the vendor UI.
   - `UPGRADE_AUTH_TOKEN` (`system/upgrade_auth_token`) is bound into five
     projects, so rotating it restarts all five.

**Escalation**

A swap that does not come back after a rotation is a control-plane outage. Pin
the previous `desired_version`, then restore the old value (keep it in the
staged file until the swap is verified). For Cloak, never drop the old key from
`CLOAK_KEYS` while the dry run still counts V1 rows: a lost key means every
secret under it is unrecoverable. Page the operator.
