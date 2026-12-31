defmodule OpsCenter.Monitoring.Rules.BackupStaleTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.BackupStale

  @now ~U[2026-07-30 12:00:00Z]

  defp db(attrs) do
    Map.merge(
      %{name: "example_app", last_backup_at: nil, inserted_at: ~U[2026-01-01 00:00:00Z]},
      attrs
    )
  end

  describe "finding_for/2" do
    test "a fresh backup is silent" do
      assert BackupStale.finding_for(db(%{last_backup_at: ~U[2026-07-30 02:00:00Z]}), @now) == []
    end

    test "just inside the window is still silent" do
      # 35h old — one missed run plus slack, deliberately tolerated.
      assert BackupStale.finding_for(db(%{last_backup_at: ~U[2026-07-29 01:00:00Z]}), @now) == []
    end

    test "past the window fires, naming the database and its age" do
      # 7 days old — this is the state ops_center was actually in on 2026-07-30.
      [finding] = BackupStale.finding_for(db(%{last_backup_at: ~U[2026-07-23 02:00:00Z]}), @now)

      assert finding.scope_key == "example_app"
      assert finding.severity == :warning
      assert finding.message =~ "example_app"
      assert finding.message =~ "last successful backup"
      assert finding.metadata["age_seconds"] > 36 * 3600
    end

    test "never backed up is CRITICAL, not a warning" do
      # example_app's real state: no dump at all in the retention window.
      [finding] = BackupStale.finding_for(db(%{last_backup_at: nil}), @now)

      assert finding.severity == :critical
      assert finding.message =~ "NEVER been backed up"
      assert finding.metadata["last_backup_at"] == nil
    end

    test "databases the backup excludes by design never alert" do
      # `get_databases()` in the backup script selects
      # `WHERE datistemplate = false AND datname NOT IN ('postgres')`, so these
      # can never carry a timestamp. Found live: the rule lit up for `postgres`
      # alongside the seven real databases, which would have been red forever.
      for name <- ~w(postgres template0 template1) do
        assert BackupStale.finding_for(db(%{name: name, last_backup_at: nil}), @now) == [],
               "#{name} is never dumped and must not alert"
      end
    end

    # B-85
    test "a MySQL or MariaDB database is named with its engine" do
      for engine <- [:mysql, :mariadb] do
        [finding] = BackupStale.finding_for(db(%{name: "shop", engine: engine}), @now)

        assert finding.message =~ "shop (#{engine})"
        assert finding.metadata["engine"] == to_string(engine)
        assert finding.scope_key == "shop"
      end
    end

    test "a PostgreSQL database keeps its message and says its engine in the metadata" do
      [finding] = BackupStale.finding_for(db(%{engine: :postgresql}), @now)

      assert finding.message ==
               "Database backup stale: example_app has NEVER been backed up successfully"

      assert finding.metadata["engine"] == "postgresql"
    end

    test "a Redis row never alerts: db-backup does not dump Redis" do
      assert BackupStale.finding_for(db(%{name: "shop", engine: :redis}), @now) == []
    end

    test "a brand-new database is not accused before its first nightly run" do
      never_dumped_but_new =
        db(%{last_backup_at: nil, inserted_at: DateTime.shift(@now, hour: -1)})

      assert BackupStale.finding_for(never_dumped_but_new, @now) == []
    end

    test "a partial run leaves ONLY the failed databases alerting" do
      # The 2026-07-30 shape: 5 of 7 dumped, example_app and ops_center did not.
      # Because only successes advance last_backup_at, exactly those two age out.
      fresh = ~U[2026-07-30 02:00:00Z]
      stale = ~U[2026-07-23 02:00:00Z]

      rows = [
        db(%{name: "blog", last_backup_at: fresh}),
        db(%{name: "other_app", last_backup_at: fresh}),
        db(%{name: "chat-vm", last_backup_at: fresh}),
        db(%{name: "coding_agent_memory", last_backup_at: fresh}),
        db(%{name: "third_app", last_backup_at: fresh}),
        db(%{name: "example_app", last_backup_at: stale}),
        db(%{name: "ops_center", last_backup_at: stale})
      ]

      named =
        rows |> Enum.flat_map(&BackupStale.finding_for(&1, @now)) |> Enum.map(& &1.scope_key)

      assert Enum.sort(named) == ["example_app", "ops_center"]
    end
  end

  describe "rule contract" do
    test "ships in shadow and declares a runbook that exists" do
      assert BackupStale.route() == :notify
      assert %DateTime{} = BackupStale.shadow_until()

      path = Path.join("infrastructure/runbooks", BackupStale.runbook_path())
      assert File.exists?(path), "missing runbook at #{path} — boot enforces this"
    end

    test "the remediation hint points at the host that actually runs backups" do
      hint = BackupStale.remediation_hint()

      # The failure mode is that an operator looks in ops_center. Backups run on
      # the db_voter host as a systemd unit.
      assert hint =~ "db-backup"
      assert hint =~ "server3"
    end

    test "the hint covers MySQL: the pass is opt-in and runs where a member is local" do
      hint = BackupStale.remediation_hint()

      assert hint =~ "db_backup_mysql_enabled"
      assert hint =~ "MySQL"
    end
  end
end
