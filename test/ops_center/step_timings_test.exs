defmodule OpsCenter.StepTimingsTest do
  @moduledoc """
  B-2321 P1: build step timings collected from finished `build_queue` rows
  into `step_timings`, and the percentile read the deadlines will use.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.FleetStatus
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.CollectBuildTimings
  alias OpsCenter.Repo
  alias OpsCenter.StepTimings

  @t0 ~U[2026-10-27 10:00:00.000000Z]

  defp build_row(overrides) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        project_slug: "proj",
        status: "done",
        source_ref: "abc123",
        claimed_by: "build_agent_x@10.0.0.1",
        claimed_at: @t0,
        finished_at: DateTime.shift(@t0, second: 100),
        current_step: "cleanup",
        step_started_at: DateTime.shift(@t0, second: 95),
        steps_completed: [
          %{"step" => "clone", "duration_ms" => 10_000, "completed_at" => "2026-10-27T10:00:10Z"},
          %{
            "step" => "compile",
            "duration_ms" => 60_000,
            "completed_at" => "2026-10-27T10:01:10Z"
          },
          %{"step" => "cleanup", "duration_ms" => 5_000, "completed_at" => "2026-10-27T10:01:40Z"}
        ],
        error_message: nil
      },
      overrides
    )
  end

  describe "build_rows/1" do
    test "a done build: one ok row per completed step plus the total" do
      rows = StepTimings.build_rows(build_row(%{}))

      assert Enum.map(rows, &{&1.step, &1.duration_ms, &1.outcome}) == [
               {"clone", 10_000, :ok},
               {"compile", 60_000, :ok},
               {"cleanup", 5_000, :ok},
               {"total", 100_000, :ok}
             ]

      assert Enum.all?(rows, &(&1.kind == :build and &1.project_slug == "proj"))
      assert Enum.all?(rows, &String.starts_with?(&1.run_ref, "build_queue:"))
      assert hd(rows).occurred_at == ~U[2026-10-27 10:00:10Z]
      assert hd(rows).runner == "build_agent_x@10.0.0.1"
    end

    test "a failed build records the step it died in, timed from its start" do
      row =
        build_row(%{
          status: "failed",
          current_step: "release",
          step_started_at: DateTime.shift(@t0, second: 80),
          steps_completed: [%{"step" => "clone", "duration_ms" => 10_000}],
          error_message: "mix release failed"
        })

      assert Enum.map(StepTimings.build_rows(row), &{&1.step, &1.duration_ms, &1.outcome}) == [
               {"clone", 10_000, :ok},
               {"release", 20_000, :failed},
               {"total", 100_000, :failed}
             ]
    end

    test "a build reaped on the age bound is a timeout; an orphan reap is a failure" do
      timeout =
        build_row(%{
          status: "failed",
          error_message: "reaped: age bound: :building for 5401s (> 5400s)"
        })

      orphan =
        build_row(%{
          status: "failed",
          error_message: "reaped: orphaned: claiming builder x is not among live replicas"
        })

      assert %{outcome: :timeout} = List.last(StepTimings.build_rows(timeout))
      assert %{outcome: :failed} = List.last(StepTimings.build_rows(orphan))
    end

    test "malformed entries are skipped, not crashed on; no claimed_at means no total" do
      row =
        build_row(%{
          claimed_at: nil,
          steps_completed: [
            %{"step" => "clone", "duration_ms" => "10"},
            %{"duration_ms" => 5},
            %{"step" => "compile", "duration_ms" => -1},
            %{"step" => "total", "duration_ms" => 1},
            %{"step" => "deps", "duration_ms" => 7}
          ]
        })

      assert [%{step: "deps", duration_ms: 7, occurred_at: occurred}] =
               StepTimings.build_rows(row)

      # No completed_at on the entry: falls back to the row's finish time.
      assert occurred == DateTime.shift(@t0, second: 100)
    end

    test "an unfinished row yields nothing" do
      assert StepTimings.build_rows(build_row(%{finished_at: nil})) == []
    end
  end

  describe "record/1" do
    test "re-sending a run inserts nothing new" do
      rows = StepTimings.build_rows(build_row(%{}))

      assert StepTimings.record(rows) == 4
      assert StepTimings.record(rows) == 0
      assert count() == 4
    end

    test "rejects an unknown kind or outcome instead of storing it" do
      [row | _] = StepTimings.build_rows(build_row(%{}))

      assert_raise ArgumentError, ~r/invalid kind/, fn ->
        StepTimings.record([%{row | kind: :deploy}])
      end

      assert_raise ArgumentError, ~r/invalid outcome/, fn ->
        StepTimings.record([%{row | outcome: :maybe}])
      end
    end
  end

  describe "collect_builds/1 and the job" do
    test "collects a build finished through the real BuildQueue actions, once" do
      project =
        Factory.create!(:project, %{slug: "timings-#{System.unique_integer([:positive])}"})

      row = finished_build!(project.id, [%{"step" => "clone", "duration_ms" => 1_200}], :done)

      assert :ok = CollectBuildTimings.perform(%Oban.Job{})

      steps =
        Repo.query!(
          "SELECT step, duration_ms, outcome, run_ref FROM step_timings WHERE project_slug = $1 ORDER BY step",
          [project.slug]
        ).rows

      assert [["clone", 1_200, "ok", run_ref], ["total", total_ms, "ok", run_ref]] = steps
      assert run_ref == "build_queue:#{row.id}"
      # claimed_at was backdated 90s before the finish.
      assert_in_delta total_ms, 90_000, 5_000

      # The next run re-scans the overlap window and adds nothing.
      assert :ok = CollectBuildTimings.perform(%Oban.Job{})
      assert count(project.slug) == 2
    end

    test "after the first run, only builds since the last collected one are scanned" do
      project =
        Factory.create!(:project, %{slug: "timings-inc-#{System.unique_integer([:positive])}"})

      _old = finished_build!(project.id, [%{"step" => "clone", "duration_ms" => 1}], :done)
      assert StepTimings.collect_new_builds() > 0

      _new = finished_build!(project.id, [%{"step" => "clone", "duration_ms" => 2}], :failed)
      assert StepTimings.collect_new_builds() == 2
      assert count(project.slug) == 4
    end
  end

  describe "stats/3" do
    setup do
      # Five warm ok runs: compile 10..50s, total = compile + 5s (so the
      # unaccounted gap is 5s every time), plus one failed and one cold run
      # that the default filters must leave out.
      for {n, i} <- Enum.with_index([10, 20, 30, 40, 50]) do
        # The 50s run is the most recent, so `last: 2` picks 50s and 40s.
        insert_run!("ok-#{i}", [{"compile", n * 1_000}], n * 1_000 + 5_000, :ok, false, 4 - i)
      end

      insert_run!("failed", [{"compile", 999_000}], 999_000, :failed, false, 10)
      insert_run!("cold", [{"compile", 888_000}], 888_000, :ok, true, 11)
      :ok
    end

    test "percentiles over the warm ok runs, with the unaccounted gap" do
      stats = StepTimings.stats("statproj", :build)

      assert stats.runs == 5
      assert stats.steps["compile"] == %{n: 5, p50_ms: 30_000, p90_ms: 46_000, max_ms: 50_000}
      assert stats.steps["total"].max_ms == 55_000
      assert stats.unaccounted == %{p50_ms: 5_000, p90_ms: 5_000}
    end

    test "last, outcome and cold select other runs" do
      assert StepTimings.stats("statproj", :build, last: 2).steps["compile"].max_ms == 50_000
      assert StepTimings.stats("statproj", :build, last: 2).runs == 2

      assert StepTimings.stats("statproj", :build, outcome: :failed).steps["compile"].max_ms ==
               999_000

      assert StepTimings.stats("statproj", :build, cold: true).steps["compile"].max_ms == 888_000
    end

    test "no history is an empty answer, not an error" do
      assert %{runs: 0, steps: steps, unaccounted: nil} = StepTimings.stats("nobody", :gate)
      assert steps == %{}
    end

    test "the step_timing_stats MCP action returns the same map" do
      {:ok, result} =
        FleetStatus
        |> Ash.ActionInput.for_action(:step_timing_stats, %{project: "statproj", last: 3})
        |> Ash.run_action(authorize?: false)

      assert result.runs == 3
      assert result.steps["compile"].max_ms == 50_000
    end

    test "is classified as a read-only agent tool" do
      assert :step_timing_stats in OpsCenter.Agent.Policy.read_only_mcp_tools()
    end
  end

  # --- helpers ---------------------------------------------------------------

  defp finished_build!(project_id, steps, outcome) do
    row =
      BuildQueue
      |> Ash.Changeset.for_create(
        :enqueue,
        %{
          project_id: project_id,
          source_ref: "ref#{System.unique_integer([:positive])}",
          source_branch: "main"
        },
        authorize?: false
      )
      |> Ash.create!()
      |> Ash.Changeset.for_update(:claim, %{worker_node: "test-worker"}, authorize?: false)
      |> Ash.update!()

    Repo.query!(
      "UPDATE build_queue SET claimed_at = (now() AT TIME ZONE 'utc') - interval '90 seconds' WHERE id = $1",
      [Ecto.UUID.dump!(row.id)]
    )

    row =
      row
      |> Ash.Changeset.for_update(:record_step, %{current_step: "clone", steps_completed: steps}, authorize?: false)
      |> Ash.update!()

    case outcome do
      :done ->
        row
        |> Ash.Changeset.for_update(:mark_done, %{artifact_hash: "h"}, authorize?: false)
        |> Ash.update!()

      :failed ->
        row
        |> Ash.Changeset.for_update(:mark_failed, %{error_message: "boom"}, authorize?: false)
        |> Ash.update!()
    end
  end

  defp insert_run!(id, steps, total_ms, outcome, cold, minutes_ago) do
    at = DateTime.shift(DateTime.utc_now(), minute: -minutes_ago)

    base = %{
      project_slug: "statproj",
      kind: :build,
      run_ref: "build_queue:#{id}",
      outcome: outcome,
      cold: cold,
      occurred_at: at
    }

    rows =
      for {step, ms} <- steps do
        Map.merge(base, %{
          step: step,
          duration_ms: ms,
          outcome: if(outcome == :ok, do: :ok, else: outcome)
        })
      end

    StepTimings.record(rows ++ [Map.merge(base, %{step: "total", duration_ms: total_ms})])
  end

  defp count(slug \\ nil) do
    {sql, params} =
      if slug,
        do: {"SELECT count(*) FROM step_timings WHERE project_slug = $1", [slug]},
        else: {"SELECT count(*) FROM step_timings", []}

    [[n]] = Repo.query!(sql, params).rows
    n
  end
end
