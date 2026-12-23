defmodule OpsCenter.StepTimings do
  @moduledoc """
  B-2321: the write and read side of `OpsCenter.Domain.StepTiming`, the
  shared step-timing series for builds and harness gates.

  ## Writing

  `record/1` is the only writer. It bulk-inserts with `ON CONFLICT DO
  NOTHING` on `(run_ref, step)`, so re-sending a run is harmless. It uses
  `insert_all` rather than one Ash create per row because the first
  collection backfills ~3k builds × ~15 steps.

  Builds are not pushed here. `collect_builds/1` reads finished
  `build_queue` rows instead, because build_agent marks most builds done or
  failed by writing Postgres directly (`BuildAgent.PgWriter`) and only falls
  back to `/api/internal/build-queue/:id/done`. A hook in the controller
  would miss most builds. A finished row already carries everything:
  `steps_completed` (`[%{"step", "duration_ms", "completed_at"}]`, one entry
  per completed step), the step it failed in (`current_step` +
  `step_started_at`), and `claimed_at`/`finished_at` for the total.
  `OpsCenter.Jobs.CollectBuildTimings` runs it every 5 minutes.

  Gates are pushed: the harness gate runner (coding_agent) posts each run to
  `POST /api/internal/step_timings` (`gate_rows/2` parses it), under its
  `:gate_runner` capability grant.

  ## Reading

  `stats/3` gives per-step `n`/`p50`/`p90`/`max` over a project's most
  recent runs, plus the `unaccounted` gap (total minus the sum of steps).
  """

  import Ecto.Query

  alias OpsCenter.Domain.StepTiming
  alias OpsCenter.ReadRepo
  alias OpsCenter.Repo

  @total "total"
  @chunk 1_000
  # First collection (empty table) reaches back this far: the retention
  # window, so nothing collected is pruned the same night.
  @backfill_days 90
  # Re-scan overlap on each run. Writes are idempotent, so this only costs a
  # few duplicate-skipping inserts and covers rows finished out of order.
  @overlap_seconds 3_600

  @type row :: %{
          required(:project_slug) => String.t(),
          required(:kind) => atom(),
          required(:step) => String.t(),
          required(:duration_ms) => non_neg_integer(),
          # --- write ---------------------------------------------------------------
          required(:run_ref) => String.t(),
          required(:occurred_at) => DateTime.t(),
          optional(:outcome) => atom(),
          optional(:cold) => boolean(),
          optional(:source_ref) => String.t() | nil,
          optional(:runner) => String.t() | nil
        }

  @doc "The reserved step name for a whole run."
  def total_step, do: @total

  @doc """
  Insert timing rows, skipping any `(run_ref, step)` already present.
  Returns the number of rows actually inserted.
  """
  @spec record([row()]) :: non_neg_integer()
  def record([]), do: 0

  def record(rows) when is_list(rows) do
    now = DateTime.utc_now()

    rows
    |> Enum.map(&to_insert(&1, now))
    |> Enum.chunk_every(@chunk)
    |> Enum.reduce(0, fn chunk, acc ->
      {n, _} =
        Repo.insert_all("step_timings", chunk,
          on_conflict: :nothing,
          conflict_target: [:run_ref, :step]
        )

      acc + n
    end)
  end

  defp to_insert(row, now) do
    %{
      id: Ecto.UUID.bingenerate(),
      project_slug: row.project_slug,
      kind: Atom.to_string(validate!(row.kind, StepTiming.kinds(), :kind)),
      step: row.step,
      duration_ms: row.duration_ms,
      # --- builds --------------------------------------------------------------
      outcome: Atom.to_string(validate!(Map.get(row, :outcome, :ok), StepTiming.outcomes(), :outcome)),
      cold: Map.get(row, :cold, false),
      source_ref: Map.get(row, :source_ref),
      run_ref: row.run_ref,
      runner: Map.get(row, :runner),
      occurred_at: row.occurred_at,
      inserted_at: now
    }
  end

  defp validate!(value, allowed, field) do
    if value in allowed,
      do: value,
      else: raise(ArgumentError, "invalid #{field}: #{inspect(value)}")
  end

  @doc """
  Record the timings of every build that finished (done or failed) at or
  after `since`. Returns the number of rows inserted.
  """
  @spec collect_builds(DateTime.t()) :: non_neg_integer()
  def collect_builds(%DateTime{} = since) do
    from(b in "build_queue",
      join: p in "projects",
      on: p.id == b.project_id,
      where: b.status in ["done", "failed"] and b.finished_at >= ^since,
      select: %{
        id: b.id,
        project_slug: p.slug,
        status: b.status,
        source_ref: b.source_ref,
        claimed_by: b.claimed_by,
        claimed_at: b.claimed_at,
        finished_at: b.finished_at,
        current_step: b.current_step,
        step_started_at: b.step_started_at,
        steps_completed: b.steps_completed,
        error_message: b.error_message
      }
    )
    |> Repo.all(timeout: 60_000)
    |> Enum.flat_map(&build_rows/1)
    |> record()
  end

  @doc """
  Collect builds since the last collected one (minus an overlap), or over
  the whole retention window when nothing has been collected yet. This is
  what makes the first run the backfill.
  """
  @spec collect_new_builds() :: non_neg_integer()
  def collect_new_builds do
    since =
      case Repo.one(
             from(t in "step_timings",
               where: t.kind == "build" and t.step == @total,
               select: max(t.occurred_at)
             )
           ) do
        nil -> DateTime.shift(DateTime.utc_now(), day: -@backfill_days)
        last -> last |> to_utc() |> DateTime.shift(second: -@overlap_seconds)
      end

    collect_builds(since)
  end

  @doc """
  The timing rows for one finished `build_queue` row (a plain map with the
  columns `collect_builds/1` selects). Pure, so it is tested directly.
  """
  @spec build_rows(map()) :: [row()]
  def build_rows(%{finished_at: nil}), do: []

  def build_rows(b) do
    finished_at = to_utc(b.finished_at)
    outcome = build_outcome(b.status, b.error_message)

    base = %{
      project_slug: b.project_slug,
      kind: :build,
      source_ref: b.source_ref,
      run_ref: "build_queue:#{uuid_string(b.id)}",
      runner: b.claimed_by
    }

    completed =
      for entry <- List.wrap(b.steps_completed),
          step = entry["step"],
          is_binary(step) and step != @total,
          duration = entry["duration_ms"],
          is_integer(duration) and duration >= 0 do
        Map.merge(base, %{
          step: step,
          duration_ms: duration,
          outcome: :ok,
          occurred_at: parse_time(entry["completed_at"]) || finished_at
        })
      end

    done_steps = MapSet.new(completed, & &1.step)

    # A failed build's failing step never reaches steps_completed; its
    # duration is from when it started to when the row was marked failed.
    failing =
      with true <- outcome != :ok,
           step when is_binary(step) <- b.current_step,
           false <- MapSet.member?(done_steps, step),
           %DateTime{} = started <- to_utc(b.step_started_at),
           ms when ms >= 0 <- DateTime.diff(finished_at, started, :millisecond) do
        [
          Map.merge(base, %{
            step: step,
            duration_ms: ms,
            outcome: outcome,
            occurred_at: finished_at
          })
        ]
      else
        _ -> []
      end

    total =
      with %DateTime{} = claimed <- to_utc(b.claimed_at),
           ms when ms >= 0 <- DateTime.diff(finished_at, claimed, :millisecond) do
        [
          Map.merge(base, %{
            step: @total,
            duration_ms: ms,
            outcome: outcome,
            occurred_at: finished_at
          })
        ]
      else
        _ -> []
      end

    completed ++ failing ++ total
  end

  # StaleBuildReaper's age bound ("reaped: age bound: :building for ...") is
  # a timeout; its orphan reaps and builder-reported failures are failures.
  defp build_outcome("done", _), do: :ok
  defp build_outcome(_, "reaped: age bound" <> _), do: :timeout
  defp build_outcome(_, _), do: :failed

  # --- gates ---------------------------------------------------------------
  @max_gate_steps 50
  @slug ~r/\A[a-z0-9_\-]{1,64}\z/
  @step_name ~r/\A[A-Za-z0-9_.:\-]{1,64}\z/

  @doc """
  The timing rows for one harness gate run, from the JSON body the gate
  runner posts:

      %{"project" => "other_app", "run_ref" => "gate:<id>",
        "source_ref" => sha, "runner" => vm, "cold" => bool,
        "outcome" => "ok" | "failed" | "timeout", "total_ms" => n,
        "steps" => [%{"step" => name, "duration_ms" => n, "outcome" => o}]}

  `kind` is always `:gate`: builds are collected, never posted. Pure, so it
  is tested directly. Returns `{:ok, rows}` or `{:error, reason}`.
  """
  @spec gate_rows(map(), DateTime.t()) :: {:ok, [row()]} | {:error, String.t()}
  def gate_rows(params, now \\ DateTime.utc_now())

  def gate_rows(%{} = p, now) do
    with {:ok, project} <- match(p["project"], @slug, "project"),
         {:ok, run_ref} <- run_ref(p["run_ref"]),
         {:ok, outcome} <- outcome(p["outcome"]),
         {:ok, total_ms} <- duration(p["total_ms"], "total_ms"),
         {:ok, steps} <- gate_steps(p["steps"]) do
      base = %{
        project_slug: project,
        kind: :gate,
        run_ref: run_ref,
        source_ref: short_string(p["source_ref"]),
        runner: short_string(p["runner"]),
        cold: p["cold"] == true,
        occurred_at: now
      }

      rows =
        Enum.map(steps, &Map.merge(base, &1)) ++
          [Map.merge(base, %{step: @total, duration_ms: total_ms, outcome: outcome})]

      {:ok, rows}
    end
  end

  def gate_rows(_, _), do: {:error, "body must be an object"}

  defp gate_steps(nil), do: {:ok, []}

  defp gate_steps(steps) when is_list(steps) and length(steps) <= @max_gate_steps do
    steps
    |> Enum.reduce_while({:ok, []}, fn step, {:ok, acc} ->
      with %{} <- step,
           {:ok, name} <- match(step["step"], @step_name, "step"),
           false <- name == @total,
           {:ok, ms} <- duration(step["duration_ms"], "duration_ms"),
           {:ok, outcome} <- outcome(step["outcome"]) do
        {:cont, {:ok, [%{step: name, duration_ms: ms, outcome: outcome} | acc]}}
      else
        {:error, _} = err -> {:halt, err}
        _ -> {:halt, {:error, "invalid step entry"}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, rows |> Enum.reverse() |> Enum.uniq_by(& &1.step)}
      err -> err
    end
  end

  defp gate_steps(_), do: {:error, "steps must be a list of at most #{@max_gate_steps}"}

  defp match(v, re, field) when is_binary(v) do
    if Regex.match?(re, v), do: {:ok, v}, else: {:error, "invalid #{field}"}
  end

  defp match(_, _, field), do: {:error, "invalid #{field}"}

  defp run_ref("gate:" <> rest = ref) when byte_size(rest) in 1..128, do: {:ok, ref}
  defp run_ref(_), do: {:error, "run_ref must be gate:<id>"}

  defp duration(ms, _) when is_integer(ms) and ms >= 0, do: {:ok, ms}
  defp duration(_, field), do: {:error, "invalid #{field}"}

  @outcome_names Map.new(StepTiming.outcomes(), &{Atom.to_string(&1), &1})

  defp outcome(nil), do: {:ok, :ok}

  defp outcome(name) when is_binary(name) do
    case Map.fetch(@outcome_names, name) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, "invalid outcome"}
    end
  end

  defp outcome(_), do: {:error, "invalid outcome"}

  defp short_string(v) when is_binary(v) and byte_size(v) in 1..128, do: v
  defp short_string(_), do: nil

  # --- read ----------------------------------------------------------------

  # The run selection both stats queries share: a project's most recent runs
  # of one kind, outcome and warmth, by their "total" row. Module attributes
  # keep each query one literal string.
  @runs_cte """
  WITH runs AS (
    SELECT run_ref FROM step_timings
    WHERE project_slug = $1 AND kind = $2 AND step = 'total'
      AND outcome = $3 AND cold = $4
      AND occurred_at >= (now() AT TIME ZONE 'utc') - make_interval(days => $5)
    ORDER BY occurred_at DESC
    LIMIT $6
  )
  """

  @step_stats_sql @runs_cte <>
                    """
                    SELECT step, count(*),
                           percentile_cont(0.5) WITHIN GROUP (ORDER BY duration_ms),
                           percentile_cont(0.9) WITHIN GROUP (ORDER BY duration_ms),
                           max(duration_ms)
                    FROM step_timings
                    WHERE run_ref IN (SELECT run_ref FROM runs)
                    GROUP BY step
                    """

  # Per run: total minus the sum of its steps — time no step names.
  @gap_stats_sql @runs_cte <>
                   """
                   SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY gap),
                          percentile_cont(0.9) WITHIN GROUP (ORDER BY gap)
                   FROM (
                     SELECT max(duration_ms) FILTER (WHERE step = 'total')
                            - coalesce(sum(duration_ms) FILTER (WHERE step <> 'total'), 0) AS gap
                     FROM step_timings
                     WHERE run_ref IN (SELECT run_ref FROM runs)
                     GROUP BY run_ref
                   ) g
                   """

  @doc """
  Per-step stats over a project's most recent runs of `kind`.

  Options:
    * `:days` — look-back window (default 30)
    * `:last` — at most this many most-recent runs (default 20)
    * `:outcome` — the run outcome to include (default `:ok`)
    * `:cold` — warm (`false`, default) or cold (`true`) runs

  Returns `%{runs: n, steps: %{step => %{n, p50_ms, p90_ms, max_ms}},
  unaccounted: %{p50_ms, p90_ms} | nil}`. Runs are selected by their
  `"total"` row, so a run with no total is not counted.
  """
  @spec stats(String.t(), atom() | String.t(), keyword()) :: map()
  def stats(project, kind, opts \\ []) do
    kind = to_string(kind)
    days = Keyword.get(opts, :days, 30)
    last = Keyword.get(opts, :last, 20)
    outcome = opts |> Keyword.get(:outcome, :ok) |> to_string()
    cold = Keyword.get(opts, :cold, false)

    params = [project, kind, outcome, cold, days, last]

    # B-5196: statistics over days of history tolerate replica lag.
    %{rows: step_rows} = ReadRepo.query!(@step_stats_sql, params)
    %{rows: [[gap_p50, gap_p90]]} = ReadRepo.query!(@gap_stats_sql, params)

    steps =
      Map.new(step_rows, fn [step, n, p50, p90, max] ->
        {step, %{n: n, p50_ms: round_ms(p50), p90_ms: round_ms(p90), max_ms: max}}
      end)

    %{
      project: project,
      kind: kind,
      runs: get_in(steps, [@total, :n]) || 0,
      steps: steps,
      unaccounted: if(gap_p50, do: %{p50_ms: round_ms(gap_p50), p90_ms: round_ms(gap_p90)})
    }
  end

  @doc """
  Timed-out runs of `kind` for `project` since its most recent successful
  run (warm or cold), within `:days` (default 30). A timeout means history
  under-estimated the run, so a deadline derived from history should not be
  trusted until a run succeeds again.

  Returns `%{n: count, max_ms: longest | nil}`.
  """
  @spec recent_timeouts(String.t(), atom() | String.t(), keyword()) :: map()
  def recent_timeouts(project, kind, opts \\ []) do
    kind = to_string(kind)
    since = DateTime.shift(DateTime.utc_now(), day: -Keyword.get(opts, :days, 30))

    last_ok =
      Repo.one(
        from(t in "step_timings",
          where:
            t.project_slug == ^project and t.kind == ^kind and t.step == @total and
              t.outcome == "ok" and t.occurred_at >= ^since,
          select: max(t.occurred_at)
        )

        # --- helpers -------------------------------------------------------------
      )

    after_ts = if last_ok, do: to_utc(last_ok), else: since

    {n, max_ms} =
      Repo.one(
        from(t in "step_timings",
          where:
            t.project_slug == ^project and t.kind == ^kind and t.step == @total and
              t.outcome == "timeout" and t.occurred_at > ^after_ts,
          select: {count(t.id), max(t.duration_ms)}
        )
      )

    %{n: n, max_ms: max_ms}
  end

  defp round_ms(nil), do: nil
  defp round_ms(n) when is_float(n), do: round(n)
  defp round_ms(n), do: n

  defp to_utc(nil), do: nil
  defp to_utc(%DateTime{} = dt), do: dt
  defp to_utc(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")

  defp parse_time(%DateTime{} = dt), do: dt

  defp parse_time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_time(_), do: nil

  defp uuid_string(<<_::128>> = bin), do: Ecto.UUID.load!(bin)
  defp uuid_string(s) when is_binary(s), do: s
end
