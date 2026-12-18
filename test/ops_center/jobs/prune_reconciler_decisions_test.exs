defmodule OpsCenter.Jobs.PruneReconcilerDecisionsTest do
  @moduledoc ~S"""
  Retention prune of the control-plane audit tables.

  This worker prunes FIVE tables, each with its own timestamp column and
  retention window, and until 2026-07-29 only `reconciler_decisions` was
  covered. That mattered when the interpolated `DELETE FROM #{table}` was
  rewritten into one literal statement per table (removing a sobelow SQL.Query
  finding): a mistyped table or column in any of the other four would have
  raised at 4:20 AM in production, inside an Oban job with `max_attempts: 1`,
  and the only symptom would have been a table quietly never being pruned.

  So every prunable table gets the same three assertions: old rows go, fresh
  rows stay, and the boundary sits where the retention constant says it does.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Jobs.PruneReconcilerDecisions
  alias OpsCenter.Repo

  # Mirrors the module attributes under test. Deliberately duplicated rather
  # than read from the module: if someone changes a retention window, this
  # should fail and make them think, not silently follow.
  @decisions_days 14
  @alerts_days 90
  @query_audits_days 30
  @vm_start_steps_days 14
  @mcp_tool_calls_days 30

  defp count(sql, params \\ []) do
    %{rows: [[n]]} = Repo.query!(sql, params)
    n
  end

  describe "reconciler_decisions" do
    test "prunes past the window, keeps everything inside it" do
      project = OpsCenter.Factory.create!(:project)
      server = OpsCenter.Factory.create!(:server)
      project_id = Ecto.UUID.dump!(project.id)
      server_id = Ecto.UUID.dump!(server.id)

      insert = fn age ->
        Repo.query!(
          """
          INSERT INTO reconciler_decisions (id, project_id, server_id, decision, reason, shadow, inserted_at, updated_at)
          VALUES (gen_random_uuid(), $1, $2, 'converged', 'test', true,
                  (now() AT TIME ZONE 'utc') - make_interval(days => $3),
                  (now() AT TIME ZONE 'utc') - make_interval(days => $3))
          """,
          [project_id, server_id, age]
        )
      end

      Enum.each([@decisions_days + 6, @decisions_days + 1, @decisions_days - 1, 0], insert)

      assert :ok = PruneReconcilerDecisions.perform(%Oban.Job{})

      assert count("SELECT count(*) FROM reconciler_decisions WHERE project_id = $1", [project_id]) ==
               2
    end
  end

  describe "alerts" do
    test "prunes RESOLVED rows past the window but never an open one, however old" do
      # The status predicate used to live in an interpolated `extra_where`
      # fragment. If the rewrite had dropped it, this worker would silently
      # start deleting open alerts — the loudest possible data loss, from a
      # retention job nobody watches.
      # `alerts` carries a unique index on (service_name, alert_type) — one row
      # per service+type, upserted — so each fixture needs its own type.
      insert = fn type, status, age ->
        Repo.query!(
          """
          INSERT INTO alerts (id, service_name, alert_type, status, inserted_at, updated_at)
          VALUES (gen_random_uuid(), 'prune-test', $1, $2,
                  (now() AT TIME ZONE 'utc') - make_interval(days => $3),
                  (now() AT TIME ZONE 'utc') - make_interval(days => $3))
          """,
          [type, status, age]
        )
      end

      insert.("disk_high", "resolved", @alerts_days + 5)
      insert.("memory_high", "resolved", @alerts_days - 1)
      insert.("cpu_high", "active", @alerts_days + 5)

      assert :ok = PruneReconcilerDecisions.perform(%Oban.Job{})

      rows = "SELECT count(*) FROM alerts WHERE service_name = 'prune-test'"
      assert count(rows) == 2
      assert count(rows <> " AND status = 'active'") == 1, "an open alert must never be pruned"
      assert count(rows <> " AND status = 'resolved'") == 1
    end
  end

  describe "query_audits" do
    test "prunes past the window, keeps fresher rows" do
      insert = fn age ->
        Repo.query!(
          """
          INSERT INTO query_audits (id, project_slug, outcome, executed_at, inserted_at, updated_at)
          VALUES (gen_random_uuid(), 'prune-test', 'ok',
                  (now() AT TIME ZONE 'utc') - make_interval(days => $1),
                  (now() AT TIME ZONE 'utc'), (now() AT TIME ZONE 'utc'))
          """,
          [age]
        )
      end

      Enum.each([@query_audits_days + 5, @query_audits_days - 1], insert)

      assert :ok = PruneReconcilerDecisions.perform(%Oban.Job{})

      assert count("SELECT count(*) FROM query_audits WHERE project_slug = 'prune-test'") == 1
    end
  end

  describe "vm_start_steps" do
    test "prunes on occurred_at, not inserted_at" do
      # occurred_at is the event clock; inserted_at is when telemetry landed.
      # Both rows below are inserted NOW, so a prune keyed on the wrong column
      # deletes nothing and the table grows forever.
      insert = fn age ->
        Repo.query!(
          """
          INSERT INTO vm_start_steps (id, project_slug, step, duration_ms, outcome, occurred_at, inserted_at, updated_at)
          VALUES (gen_random_uuid(), 'prune-test', 'total', 100, 'ok',
                  (now() AT TIME ZONE 'utc') - make_interval(days => $1),
                  (now() AT TIME ZONE 'utc'), (now() AT TIME ZONE 'utc'))
          """,
          [age]
        )
      end

      Enum.each([@vm_start_steps_days + 5, @vm_start_steps_days - 1], insert)

      assert :ok = PruneReconcilerDecisions.perform(%Oban.Job{})

      assert count("SELECT count(*) FROM vm_start_steps WHERE project_slug = 'prune-test'") == 1
    end
  end

  describe "mcp_tool_calls" do
    test "prunes on called_at past the window" do
      insert = fn age ->
        Repo.query!(
          """
          INSERT INTO mcp_tool_calls (id, tool_name, outcome, called_at, inserted_at)
          VALUES (gen_random_uuid(), 'prune_test_tool', 'ok',
                  (now() AT TIME ZONE 'utc') - make_interval(days => $1),
                  (now() AT TIME ZONE 'utc'))
          """,
          [age]
        )
      end

      Enum.each([@mcp_tool_calls_days + 5, @mcp_tool_calls_days - 1], insert)

      assert :ok = PruneReconcilerDecisions.perform(%Oban.Job{})

      assert count("SELECT count(*) FROM mcp_tool_calls WHERE tool_name = 'prune_test_tool'") == 1
    end
  end

  describe "the whole job" do
    test "runs clean against empty tables — every statement is valid SQL" do
      # The cheapest guard against the failure the rewrite could have caused:
      # a bad table or column name raises here rather than in the 4:20 AM job.
      assert :ok = PruneReconcilerDecisions.perform(%Oban.Job{})
      assert :ok = PruneReconcilerDecisions.perform(%Oban.Job{})
    end
  end
end
