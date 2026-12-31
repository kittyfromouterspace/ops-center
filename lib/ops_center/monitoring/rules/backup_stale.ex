defmodule OpsCenter.Monitoring.Rules.BackupStale do
  @moduledoc """
  B-821: **a database has no recent successful backup.**

  ## The gap this closes

  On 2026-07-30 `db-backup` on the db voter was found to have failed **13 of its last
  14** nightly runs. `example_app` (5.1 GB) had no dump at all in the retention
  window and `ops_center`'s newest was seven days old — while Tarsnap uploaded
  the *incomplete* set successfully every night, so the archive existed and the
  job looked green.

  Nothing alerted, for three independent reasons, and this rule is aimed at the
  class rather than any one of them:

    * `Database.last_backup_at` existed as a column, was rendered by three
      LiveViews, and was **`nil` for every database** — nothing wrote it;
    * the reader that should have written it tried to SSH from the ops_center VM,
      which has no `ssh` binary, at `FC_DEFAULT_HOST=an old host`, decommissioned six
      weeks earlier;
    * the db voter is not in the `servers` table and posts no `host_facts`, so its
      failed unit was invisible to `ControlPlaneUnitFailed` (B-822).

  ## Detection

  Per **database**, not per run. `last_backup_at` is advanced only by a
  successful dump (`Database.record_backup`), so a partial run leaves exactly the
  failed databases behind and each one alerts by name. That is the property the
  old aggregate signal lacked: "the backup succeeded" was true and useless.

  A `nil` timestamp counts as stale — a database that has never been backed up is
  the most alarming case, not an exempt one. The only softener is a grace period
  after first sighting, so a freshly-created database does not alert before its
  first nightly run has had a chance to happen.

  ## Tier

  `:notify`, scoped per database. Not `:page`: the loss is already historical by
  the time it fires, so waking someone at 3am buys nothing that the morning does
  not — but it must be loud, because the failure is invisible everywhere else.

  Ships in `:shadow`. On first deploy **every** database is stale (the column has
  never been written), so it would fire eight times at once and teach everyone to
  ignore it. Shadow lets the reporter land, backfill real timestamps, and the
  signal go quiet before it notifies.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Database
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Backup integrity is a human judgement."}

  # The backup runs nightly. 36h gives a full missed run plus slack for a long
  # dump or a late start, without letting two consecutive failures pass unseen.
  @max_age_seconds 36 * 3600

  # A database created moments ago has legitimately never been dumped. Don't
  # accuse it until a nightly run could plausibly have covered it.
  @grace_seconds 36 * 3600

  # Databases the backup deliberately never dumps, so they can never carry a
  # timestamp and would otherwise alert forever. Mirrors `get_databases()` in
  # `roles/db_backup/files/db-backup`, which selects
  # `WHERE datistemplate = false AND datname NOT IN ('postgres')`.
  #
  # Caught by watching the rule run in production on 2026-07-30: it lit up for
  # `postgres` alongside the seven real databases. A permanently-red row is worse
  # than no row — it is what teaches people to skim past this alert when it
  # finally means something.
  @never_backed_up ~w(postgres template0 template1)

  # B-85: engines `db-backup` has no pass for. A Redis row (one per project
  # ACL user on the shared instance) can never carry a timestamp either.
  @engines_not_dumped [:redis]

  @impl true
  def runbook_path, do: "backup-stale.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "F"

  # Every database is stale on first deploy because the column has never been
  # written. Graduate once the reporter has landed and the fleet is quiet.
  @impl true
  def shadow_until, do: ~U[2026-08-07 00:00:00Z]

  @impl true
  def remediation_hint do
    "A database has no successful dump inside the window. The backups run on the " <>
      "db_voter host (server3) as `db-backup.service`, NOT in ops_center: " <>
      "`systemctl status db-backup` and `journalctl -u db-backup -n 50` there. " <>
      "A MySQL/MariaDB database (the message names the engine) is dumped only where " <>
      "the MySQL pass is on (`db_backup_mysql_enabled`) AND a member runs locally: " <>
      "the db voter in a group, the replica host of an async pair. Never backed up " <>
      "usually means the pass is off; a `MySQL:` line in the journal says why a run " <>
      "refused (member not ONLINE, replication stopped or behind). " <>
      "A per-database `FAILED:` line with `canceling statement due to conflict with " <>
      "recovery` means the dump outran the replica's conflict window — that is B-821 " <>
      "(fixed with hot_standby_feedback=on + max_standby_streaming_delay=900s in " <>
      "db_voters group_vars). Re-run with `systemctl start db-backup` and confirm " <>
      "`Dump complete: N succeeded, 0 failed`. If the run is clean but this rule " <>
      "stays lit, the REPORT is broken rather than the backup: check the script's " <>
      "POST to /api/internal/backup_status."
  end

  @impl true
  def evaluate do
    case safe_read(Database) do
      {:ok, rows} -> Enum.flat_map(rows, &finding_for/1)
      _ -> []
    end
  end

  @doc """
  Pure per-database decision core. `evaluate/0` is the DB-reading shell around
  this. Public for testing.
  """
  def finding_for(db, now \\ DateTime.utc_now()) do
    cond do
      # Excluded from the dump by design — it can never carry a timestamp.
      db.name in @never_backed_up ->
        []

      engine(db) in @engines_not_dumped ->
        []

      # Never backed up, but too young to blame.
      is_nil(db.last_backup_at) and within_grace?(db, now) ->
        []

      is_nil(db.last_backup_at) ->
        [finding(db, nil, "has NEVER been backed up successfully")]

      true ->
        age = DateTime.diff(now, db.last_backup_at, :second)

        if age > @max_age_seconds do
          [finding(db, age, "last successful backup was #{hours(age)}h ago")]
        else
          []
        end
    end
  end

  defp within_grace?(db, now) do
    case Map.get(db, :inserted_at) do
      %DateTime{} = created -> DateTime.diff(now, created, :second) < @grace_seconds
      _ -> false
    end
  end

  defp finding(db, age, phrase) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: db.name,
      severity: if(is_nil(age), do: :critical, else: :warning),
      message: "Database backup stale: #{label(db)} #{phrase}",
      metadata: %{
        "database" => db.name,
        "engine" => to_string(engine(db)),
        "last_backup_at" => db.last_backup_at && DateTime.to_iso8601(db.last_backup_at),
        "age_seconds" => age,
        "max_age_seconds" => @max_age_seconds
      }
    }
  end

  # B-85: rows are keyed on (engine, name). PostgreSQL keeps the bare name.
  defp engine(db), do: Map.get(db, :engine) || :postgresql

  defp label(db) do
    case engine(db) do
      :postgresql -> db.name
      other -> "#{db.name} (#{other})"
    end
  end

  defp hours(seconds), do: Float.round(seconds / 3600, 1)
end
