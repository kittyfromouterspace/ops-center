defmodule OpsCenter.Monitoring.Rules.MigrationLockStuckTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.MigrationLockStuck

  # 2026-06-25 exampleapp outage canary: a migrate wedging the schema_migrations
  # lock. findings/3 is the pure core; evaluate/0 wraps it around an
  # instance-wide pg_stat_activity query on the leader (untested here — no DB).

  describe "findings/3" do
    test "quiet below the stuck threshold (normal/brief contention)" do
      assert MigrationLockStuck.findings("example_app", 1, 0) == []
      assert MigrationLockStuck.findings("example_app", 3, 179) == []
    end

    test "warning when one connection holds the lock past the stuck threshold" do
      assert [%Finding{severity: :warning} = f] =
               MigrationLockStuck.findings("example_app", 1, 200)

      assert f.rule_module == MigrationLockStuck
      assert f.scope_key == "migration_lock:example_app"
      assert f.message =~ "LOCK TABLE schema_migrations"
      assert f.metadata["database"] == "example_app"
    end

    test "critical once it crosses the wedge threshold (the 2026-06-25 shape)" do
      assert [%Finding{severity: :critical}] = MigrationLockStuck.findings("example_app", 2, 700)
    end

    test "critical when several connections are blocked (active deploy wedge)" do
      assert [%Finding{severity: :critical} = f] =
               MigrationLockStuck.findings("example_app", 4, 200)

      assert f.metadata["blocked_connections"] == 4
    end
  end
end
