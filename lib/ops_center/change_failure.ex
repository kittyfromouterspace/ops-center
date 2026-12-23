defmodule OpsCenter.ChangeFailure do
  @moduledoc """
  Change-failure rate per project — the DORA signal for "is this kind of
  change likely to hurt production" (B-2016, stage 3 of B-2008).

  Built entirely from data the control plane already records:

    * a **deploy** is one artifact rolled out to a project: the
      `swap_attempts` rows sharing `(project, target_version)` whose outcome
      is `:converged` or `:rolled_back` (`:abandoned` attempts were
      superseded by a fresher intent and are not deploys);
    * a deploy **failed** when any of its swaps rolled back, or when a
      project-scoped incident (`incidents.scope_key` = project slug — the
      project rules use the slug as scope) opened within `window_hours` after
      it converged and before the project's next deploy;
    * the deployed commits come from the artifact's B-738 commit range
      (`build_artifacts.source_ref_from..source_ref`, `commit_count`,
      `changed_paths`), so a failure names the paths it shipped.

  `compute/4` is pure (lists in, report out) and carries the logic; `report/1`
  loads the rows. Failures carry the range's `Ticket:` trailers as recorded by
  build_agent (`build_artifacts.tickets`, B-2021); `top_failed_tickets` ranks
  the tickets most often behind a failed deploy. Artifacts built before
  B-2021 have `tickets: nil` (unknown), never `[]`.

  B-2251 — a rollback is judged per server, by that server's LAST attempt at
  the version. A rollback healed by a later attempt that served the version
  (converged, or `:served` below) is a `transient_rollback`, not a failed
  change: on 2026-10-24 coding_agent 71d08f0f907a failed its first health
  check on a compute host, rolled back, went live on the retry two minutes later —
  and counted as a failure, as did a VM whose tap device died
  (580314313c5c, 2026-10-21). `:served` is an attempt the SwapLedger closed
  as `:abandoned` after it reached `:swap_drain` / `:swap_reap_old`: the new
  VM was already taking traffic (the ledger's `:superseded` / `:degenerate`
  close of a swap that succeeded but never ended itself).
  """

  # B-5196: report reads, lag-tolerant: the read replica when it runs.
  alias OpsCenter.ReadRepo

  @default_days 30
  @default_window_hours 24
  @top_paths 10

  @typedoc "One swap attempt row."
  @type swap :: %{
          project: binary(),
          version: binary(),
          outcome: :converged | :rolled_back | :served,
          started_at: DateTime.t(),
          ended_at: DateTime.t() | nil,
          server: binary() | nil
        }

  @typedoc "One build artifact row (B-738 range fields)."
  @type artifact :: %{
          hash: binary(),
          source_ref: binary() | nil,
          source_ref_from: binary() | nil,
          commit_count: integer() | nil,
          changed_paths: [binary()] | nil,
          tickets: [binary()] | nil
        }

  @typedoc "One incident row."
  @type incident :: %{
          id: binary(),
          scope_key: binary() | nil,
          opened_at: DateTime.t(),
          severity: binary() | nil
        }

  @doc """
  Load the last `days` of swaps, their artifacts and incidents, and compute
  the per-project report.

  Options: `:project` (slug; omit for every project), `:days` (default 30),
  `:window_hours` (default 24), `:now` (for tests).
  """
  @spec report(keyword()) :: {:ok, map()}
  def report(opts \\ []) do
    days = positive(opts[:days], @default_days)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    since = DateTime.shift(now, day: -days)

    swaps = load_swaps(since, opts[:project])
    artifacts = swaps |> Enum.map(& &1.version) |> Enum.uniq() |> load_artifacts()
    incidents = load_incidents(since)

    {:ok, compute(swaps, artifacts, incidents, Keyword.merge(opts, days: days, now: now))}
  end

  @doc """
  The report for already-loaded rows. Pure.

  Returns `%{"days", "window_hours", "projects" => [per-project map]}`, each
  project with `deploys`, `failed`, `change_failure_rate` (0.0..1.0, nil
  without deploys), `failures` (version, source range, reason, incident ids,
  changed paths) and `top_failed_paths` (most frequent path prefixes among
  failed deploys).
  """
  @spec compute([swap()], [artifact()], [incident()], keyword()) :: map()
  def compute(swaps, artifacts, incidents, opts \\ []) do
    window = positive(opts[:window_hours], @default_window_hours) * 3600
    by_hash = Map.new(artifacts, &{&1.hash, &1})

    projects =
      swaps
      |> Enum.group_by(& &1.project)
      |> Enum.map(fn {project, project_swaps} ->
        deploys = project_swaps |> deploys() |> Enum.sort_by(& &1.started_at, DateTime)
        project_incidents = Enum.filter(incidents, &(&1.scope_key == project))
        judged = judge(deploys, project_incidents, window)
        project_report(project, judged, by_hash)
      end)
      |> Enum.sort_by(&{-&1["failed"], &1["project"]})

    %{
      "days" => positive(opts[:days], @default_days),
      "window_hours" => div(window, 3600),
      "projects" => projects
    }
  end

  # --- deploys ---

  # One deploy per artifact version: earliest start, latest served end. It
  # rolled back when some server's LAST attempt at it rolled back (B-2251);
  # an earlier rollback a later attempt healed is counted as transient.
  defp deploys(swaps) do
    swaps
    |> Enum.group_by(& &1.version)
    |> Enum.map(fn {version, rows} ->
      served_ends =
        for %{outcome: o, ended_at: %DateTime{} = t} <- rows, o in [:converged, :served], do: t

      per_server =
        rows
        |> Enum.group_by(&Map.get(&1, :server))
        |> Enum.map(fn {_server, attempts} ->
          Enum.sort_by(attempts, & &1.started_at, DateTime)
        end)

      %{
        version: version,
        started_at: rows |> Enum.map(& &1.started_at) |> Enum.min(DateTime),
        converged_at: if(served_ends == [], do: nil, else: Enum.max(served_ends, DateTime)),
        rolled_back?: Enum.any?(per_server, &(List.last(&1).outcome == :rolled_back)),
        transient_rollbacks: per_server |> Enum.map(&healed_rollbacks/1) |> Enum.sum()
      }
    end)
  end

  # Rollbacks on one server that a later attempt served the version after.
  defp healed_rollbacks(attempts) do
    {count, _pending} =
      Enum.reduce(attempts, {0, 0}, fn
        %{outcome: :rolled_back}, {count, pending} -> {count, pending + 1}
        %{outcome: o}, {count, pending} when o in [:converged, :served] -> {count + pending, 0}
      end)

    count
  end

  # Attach a verdict to each deploy. An incident counts against the deploy
  # it follows within the window, and never against a later deploy's turf.
  defp judge(deploys, incidents, window) do
    next_starts = deploys |> Enum.drop(1) |> Enum.map(& &1.started_at) |> Kernel.++([nil])

    deploys
    |> Enum.zip(next_starts)
    |> Enum.map(fn {deploy, next_start} ->
      hits = incidents_after(deploy, next_start, incidents, window)

      reason =
        cond do
          deploy.rolled_back? -> "rolled_back"
          hits != [] -> "incident_within_window"
          true -> nil
        end

      Map.merge(deploy, %{reason: reason, incidents: Enum.map(hits, & &1.id)})
    end)
  end

  defp incidents_after(%{converged_at: nil}, _next, _incidents, _window), do: []

  defp incidents_after(%{converged_at: at}, next_start, incidents, window) do
    until = DateTime.shift(at, second: window)

    Enum.filter(incidents, fn i ->
      DateTime.after?(i.opened_at, at) and
        DateTime.compare(i.opened_at, until) != :gt and
        (next_start == nil or DateTime.before?(i.opened_at, next_start))
    end)
  end

  # --- report ---

  defp project_report(project, judged, by_hash) do
    failed = Enum.filter(judged, & &1.reason)
    total = length(judged)

    failures =
      Enum.map(failed, fn d ->
        a = Map.get(by_hash, d.version, %{})

        %{
          "version" => String.slice(d.version, 0, 12),
          "source_ref" => a[:source_ref],
          "source_ref_from" => a[:source_ref_from],
          "commit_count" => a[:commit_count],
          "reason" => d.reason,
          "incidents" => d.incidents,
          "converged_at" => d.converged_at && DateTime.to_iso8601(d.converged_at),
          "changed_paths" => a[:changed_paths],
          "tickets" => a[:tickets]
        }
      end)

    %{
      "project" => project,
      "deploys" => total,
      "failed" => length(failed),
      "transient_rollbacks" => judged |> Enum.map(& &1.transient_rollbacks) |> Enum.sum(),
      "change_failure_rate" => if(total == 0, do: nil, else: Float.round(length(failed) / total, 3)),
      "failures" => failures,
      "top_failed_paths" => top_paths(failures),
      "top_failed_tickets" => top_tickets(failures)
    }
  end

  # Path prefixes (two segments: "lib/example_app", "priv/repo") weighted by
  # how many failed deploys touched them — where the risk concentrates.
  defp top_paths(failures) do
    failures
    |> Enum.flat_map(fn f -> (f["changed_paths"] || []) |> Enum.map(&prefix/1) |> Enum.uniq() end)
    |> Enum.frequencies()
    |> Enum.sort_by(fn {path, n} -> {-n, path} end)
    |> Enum.take(@top_paths)
    |> Enum.map(fn {path, n} -> %{"path" => path, "failed_deploys" => n} end)
  end

  # B-2021: tickets weighted by how many failed deploys shipped them.
  defp top_tickets(failures) do
    failures
    |> Enum.flat_map(&(&1["tickets"] || []))
    |> Enum.frequencies()
    |> Enum.sort_by(fn {ticket, n} -> {-n, ticket} end)
    |> Enum.take(@top_paths)
    |> Enum.map(fn {ticket, n} -> %{"ticket" => ticket, "failed_deploys" => n} end)
  end

  defp prefix(path), do: path |> Path.split() |> Enum.take(2) |> Path.join()

  defp positive(n, _default) when is_integer(n) and n > 0, do: n
  defp positive(_n, default), do: default

  # --- loading (raw SQL, like FleetStatus: a read-only join across writers) ---

  defp load_swaps(since, project) do
    project = if is_binary(project) and project != "", do: project

    """
    SELECT p.slug, s.target_version, s.outcome::text, s.phase::text, s.server_id::text,
           s.started_at, s.ended_at
    FROM swap_attempts s
    JOIN projects p ON p.id = s.project_id
    WHERE s.started_at >= $1 AND s.outcome IN ('converged', 'rolled_back', 'abandoned')
      AND ($2::text IS NULL OR p.slug = $2::text)
    """
    |> ReadRepo.query!([since, project])
    |> Map.get(:rows)
    |> Enum.flat_map(fn [slug, version, outcome, phase, server, started, ended] ->
      case swap_outcome(outcome, phase) do
        nil ->
          []

        outcome ->
          [
            %{
              project: slug,
              version: version,
              outcome: outcome,
              server: server,
              started_at: utc(started),
              ended_at: utc(ended)
            }
          ]
      end
    end)
  end

  @doc false
  # The deploy-relevant outcome of a swap_attempts row (B-2251). An abandoned
  # attempt counts only when it got as far as serving the new VM — an earlier
  # abandon was superseded by a fresher intent and is not a deploy.
  def swap_outcome("converged", _phase), do: :converged
  def swap_outcome("rolled_back", _phase), do: :rolled_back
  def swap_outcome("abandoned", phase) when phase in ["swap_drain", "swap_reap_old"], do: :served
  def swap_outcome(_outcome, _phase), do: nil

  defp load_artifacts([]), do: []

  defp load_artifacts(hashes) do
    """
    SELECT artifact_hash, source_ref, source_ref_from, commit_count, changed_paths, tickets
    FROM build_artifacts WHERE artifact_hash = ANY($1)
    """
    |> ReadRepo.query!([hashes])
    |> Map.get(:rows)
    |> Enum.map(fn [hash, ref, from, count, paths, tickets] ->
      %{
        hash: hash,
        source_ref: ref,
        source_ref_from: from,
        commit_count: count,
        changed_paths: paths,
        tickets: tickets
      }
    end)
  end

  defp load_incidents(since) do
    """
    SELECT id::text, scope_key, opened_at, severity_peak::text
    FROM incidents WHERE opened_at >= $1
    """
    |> ReadRepo.query!([since])
    |> Map.get(:rows)
    |> Enum.map(fn [id, scope, opened, severity] ->
      %{id: id, scope_key: scope, opened_at: utc(opened), severity: severity}
    end)
  end

  defp utc(nil), do: nil
  defp utc(%DateTime{} = t), do: t
  defp utc(%NaiveDateTime{} = t), do: DateTime.from_naive!(t, "Etc/UTC")
end
