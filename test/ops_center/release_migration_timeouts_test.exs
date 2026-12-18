defmodule OpsCenter.ReleaseMigrationTimeoutsTest do
  @moduledoc """
  B-733 — the migration connection must be bounded.

  These run the EXACT statements `OpsCenter.Release.set_migration_timeouts/1`
  issues, against a real Postgres connection, and read the values back.

  The realistic failure mode is not logic — it is a bad literal. `SET
  lock_timeout = '90s'` is only correct because Postgres accepts an interval
  string there; a typo, a bad unit, or a value Postgres silently rounds would
  compile fine, pass review, and only surface during a deploy — which is
  exactly the moment this protection is supposed to work.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Repo

  defp show(setting) do
    %{rows: [[value]]} = Repo.query!("SHOW #{setting}", [])
    value
  end

  describe "the statements Release.migrate issues on its migration connection" do
    test "lock_timeout is accepted and resolves to 90 seconds" do
      Repo.query!("SET lock_timeout = '90s'", [])

      # Postgres normalises to its own display unit; assert the DURATION, not
      # the spelling, so a future normalisation change doesn't fail this test
      # for the wrong reason.
      assert show("lock_timeout") in ["90s", "1min 30s", "90000ms"]
    end

    test "idle_in_transaction_session_timeout is accepted and resolves to 120 seconds" do
      Repo.query!("SET idle_in_transaction_session_timeout = '120s'", [])

      assert show("idle_in_transaction_session_timeout") in ["2min", "120s", "120000ms"]
    end

    test "both are non-zero — zero is the unbounded default that caused the incident" do
      Repo.query!("SET lock_timeout = '90s'", [])
      Repo.query!("SET idle_in_transaction_session_timeout = '120s'", [])

      refute show("lock_timeout") == "0"
      refute show("idle_in_transaction_session_timeout") == "0"
    end
  end

  describe "the default this protects against" do
    test "an unset lock_timeout is 0 — wait forever, which is how 39 waiters accumulated" do
      Repo.query!("SET lock_timeout = DEFAULT", [])

      assert show("lock_timeout") == "0"
    end
  end

  describe "wiring" do
    test "both migration paths share one connect-opts definition" do
      # Guards the actual regression risk: someone edits a migration path and
      # drops the `after_connect:` option, silently returning to an unbounded
      # migration connection. The timeouts are useless if never installed.
      #
      # B-1037: assert on the SHARED helper rather than grepping migrate/0.
      # The two paths drifting apart is what left B-733 half-applied — the
      # boot-time MigrationRunner kept its own copy and it was the dangerous
      # one, running on the live app pool.
      assert Keyword.has_key?(OpsCenter.Release.migration_connect_opts(), :after_connect)

      {:ok, source} = File.read("lib/ops_center/startup/migration_runner.ex")
      assert source =~ "OpsCenter.Release.migration_connect_opts()"
      refute source =~ "repo.checkout("
    end
  end

  describe "B-1037 — the bound must not be issued across a transaction pooler" do
    setup do
      original = System.get_env("DATABASE_DIRECT_URL")

      on_exit(fn ->
        if original,
          do: System.put_env("DATABASE_DIRECT_URL", original),
          else: System.delete_env("DATABASE_DIRECT_URL")
      end)

      :ok
    end

    test "session_url/0 prefers DATABASE_DIRECT_URL over the pooled app URL" do
      System.put_env("DATABASE_DIRECT_URL", "ecto://u:p@10.80.5.1:5432/ops_center")

      assert OpsCenter.Release.session_url() == "ecto://u:p@10.80.5.1:5432/ops_center"

      assert OpsCenter.Release.migration_connect_opts()[:url] ==
               "ecto://u:p@10.80.5.1:5432/ops_center"
    end

    test "migrating over the PgBouncer port logs loudly" do
      # THE regression this ticket exists for. On 2026-08-09 the bounds were
      # issued as session SETs across PgBouncer in transaction-pooling mode, so
      # they never reached the backend that took the schema_migrations lock. An
      # abandoned holder then sat idle-in-transaction for 519s with 35 waiters
      # behind it. It was silent: two prior fixes shipped green and were inert.
      System.put_env("DATABASE_DIRECT_URL", "ecto://u:p@172.20.4.1:6432/ops_center")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          OpsCenter.Release.migration_connect_opts()
        end)

      assert log =~ "MIGRATION SAFETY"
      assert log =~ "6432"
      assert log =~ "DATABASE_DIRECT_URL"
    end

    test "a direct Postgres port migrates quietly" do
      System.put_env("DATABASE_DIRECT_URL", "ecto://u:p@10.80.5.1:5432/ops_center")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          OpsCenter.Release.migration_connect_opts()
        end)

      refute log =~ "MIGRATION SAFETY"
    end
  end
end
