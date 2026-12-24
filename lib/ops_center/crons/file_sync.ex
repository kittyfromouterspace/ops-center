defmodule OpsCenter.Crons.FileSync do
  @moduledoc """
  B-43: syncs an app's `.opscenter/cron.yml` into its file-managed crons.

  The builder validates the file and records it, normalised, on the artifact
  (`BuildArtifact.cron_file`; nil = the commit has none). When a project's
  desired version changes, `OpsCenter.Jobs.CronFileSync` calls `sync/1`, which
  makes the project's `source: :file` crons match that version's file:

    * an entry without a row is created (`source: :file`), a row that differs
      is updated (absent keys go back to the resource defaults), and a
      file-managed row the file no longer lists is deleted;
    * manual crons (`source: :manual`) are never touched; a file entry named
      like one is refused, never overwritten;
    * an entry the resource rejects, or a non-public entry the public edge
      could not refuse, is refused (fail closed) and its existing row, if any,
      is kept;
    * `paused` is operator state and survives every sync;
    * when the desired artifact is unknown, nothing changes: missing data
      never deletes crons.

  `drift/0` runs the same plan without applying it, for /drift.
  """

  alias Ash.Resource.Info
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Infrastructure.HAProxyConfigSync

  require Ash.Query
  require Logger

  # Every field a file entry declares fully (absent = resource default).
  # `paused` is operator state; `name` is the key.
  @file_fields [
    :schedule,
    :timezone,
    :kind,
    :method,
    :path,
    :secret_env,
    :auth_header,
    :timeout_s,
    :overlap,
    :catch_up,
    :catch_up_window_s,
    :retry,
    :public,
    # B-55: command (B-44) and check-in (B-42) crons, and B-21's skip alerts.
    :command,
    :grace_s,
    :alert_on_skip
  ]

  # set_cron's default for a command cron the file gives no timeout (B-44).
  @command_timeout_s 300

  @atom_fields [:kind, :method, :overlap, :catch_up]
  @job_keys ["name" | Enum.map(@file_fields, &Atom.to_string/1)]

  @type report :: %{
          optional(:skipped) => String.t(),
          created: [String.t()],
          updated: [String.t()],
          deleted: [String.t()],
          refused: [{String.t(), String.t()}]
        }

  @doc "Makes the project's file-managed crons match its desired version's file."
  @spec sync(Ecto.UUID.t()) :: {:ok, report()}
  def sync(project_id) do
    case plan(project_id) do
      {:skip, reason} ->
        {:ok, %{skipped: reason, created: [], updated: [], deleted: [], refused: []}}

      {:ok, _project, actions} ->
        report = Enum.reduce(actions, empty_report(), &apply_action(project_id, &1, &2))
        report = Map.new(report, fn {k, v} -> {k, Enum.reverse(v)} end)

        if report.created != [] or report.updated != [] or report.deleted != [] do
          Logger.info(
            "CronFileSync project=#{project_id} created=#{inspect(report.created)} " <>
              "updated=#{inspect(report.updated)} deleted=#{inspect(report.deleted)}"
          )

          sync_edge()
        end

        if report.refused != [],
          do: Logger.warning("CronFileSync project=#{project_id} refused=#{inspect(report.refused)}")

        {:ok, report}
    end
  end

  # --- plan ---------------------------------------------------------------------
  @doc """
  Where the desired version's file and the DB disagree, per project:
  `%{project: slug, cron: name, issue: :refused | :missing | :changed | :extra, detail: text}`.
  """
  @spec drift() :: [map()]
  def drift do
    ProjectIntent
    |> Ash.Query.filter(not is_nil(desired_version))
    |> Ash.read!(authorize?: false)
    |> Enum.flat_map(fn intent ->
      case plan(intent.project_id) do
        {:ok, project, actions} -> Enum.flat_map(actions, &issue(project, &1))
        {:skip, _} -> []
      end
    end)
    |> Enum.sort_by(&{&1.project, &1.cron})
  end

  defp plan(project_id) do
    with {:ok, project} <- project(project_id),
         {:ok, jobs} <- desired_jobs(project) do
      rows = Cron.for_project!(project.id, authorize?: false)
      manual = for r <- rows, r.source == :manual, into: %{}, do: {r.name, r}
      filed = for r <- rows, r.source == :file, into: %{}, do: {r.name, r}

      entries = Enum.map(jobs, &entry(project, &1, manual, filed))
      named = MapSet.new(entries, fn {_, name, _} -> name end)

      deletes =
        for {name, row} <- filed, not MapSet.member?(named, name), do: {:delete, name, row}

      {:ok, project, Enum.map(entries, fn {action, name, data} -> {action, name, data} end) ++ deletes}
    end
  end

  defp project(id) do
    case Ash.get(Project, id, authorize?: false, not_found_error?: false) do
      {:ok, %Project{} = p} -> {:ok, p}
      _ -> {:skip, "no project #{id}"}
    end
  end

  defp desired_jobs(project) do
    with {:ok, %ProjectIntent{desired_version: hash}} when is_binary(hash) <-
           ProjectIntent.for_project(project.id, authorize?: false, not_found_error?: false),
         {:ok, %BuildArtifact{} = a} <-
           BuildArtifact.for_hash(project.id, hash, authorize?: false, not_found_error?: false) do
      {:ok, jobs(a.cron_file)}
    else
      {:ok, %ProjectIntent{}} -> {:skip, "no desired version"}
      {:ok, nil} -> {:skip, "no intent, or the desired artifact is not registered"}
      _ -> {:skip, "the desired artifact could not be read"}
    end
  end

  defp jobs(%{"jobs" => jobs}) when is_list(jobs), do: jobs
  defp jobs(_), do: []

  defp entry(project, job, manual, filed) do
    name = (is_map(job) && job["name"]) || "(unnamed)"

    with {:ok, attrs} <- attrs(job),
         :ok <- no_clash(name, manual),
         :ok <- edge_deniable(attrs) do
      case Map.fetch(filed, name) do
        {:ok, row} ->
          case changed_fields(row, attrs) do
            [] -> {:same, name, row}
            fields -> validate_update(name, row, attrs, fields)
          end

        :error ->
          validate_create(project, name, attrs)
      end
    else
      {:error, reason} -> {:refuse, name, reason}
    end
  end

  defp attrs(job) when is_map(job) do
    with :ok <- known_keys(job),
         {:ok, name} <- fetch_name(job) do
      defaults = for f <- @file_fields, into: %{}, do: {f, default(f)}

      @file_fields
      |> Enum.reduce_while({:ok, Map.put(defaults, :name, name)}, fn f, {:ok, acc} ->
        case Map.fetch(job, Atom.to_string(f)) do
          :error ->
            {:cont, {:ok, acc}}

          {:ok, v} ->
            case cast(f, v) do
              {:ok, cast} -> {:cont, {:ok, Map.put(acc, f, cast)}}
              {:error, _} = e -> {:halt, e}
            end
        end
      end)
      |> command_timeout(job)
    end
  end

  defp attrs(_), do: {:error, "the entry is not a map"}

  defp command_timeout({:ok, %{kind: :command} = attrs}, job) when not is_map_key(job, "timeout_s"),
    do: {:ok, Map.put(attrs, :timeout_s, @command_timeout_s)}

  defp command_timeout(result, _job), do: result

  defp known_keys(job) do
    case job |> Map.keys() |> Enum.reject(&(&1 in @job_keys)) do
      [] ->
        :ok

      keys ->
        {:error, "unknown key(s) #{Enum.join(keys, ", ")}: this OpsCenter version does not support them"}
    end
  end

  defp fetch_name(%{"name" => n}) when is_binary(n), do: {:ok, n}
  defp fetch_name(_), do: {:error, "the entry has no name"}

  defp default(f), do: Info.attribute(Cron, f).default

  defp cast(f, v) when f in @atom_fields and is_binary(v) do
    allowed = Info.attribute(Cron, f).constraints[:one_of]

    case Enum.find(allowed, &(Atom.to_string(&1) == String.downcase(v))) do
      nil ->
        {:error, "#{f} #{inspect(v)} is not supported by this OpsCenter version (#{Enum.join(allowed, ", ")})"}

      atom ->
        {:ok, atom}
    end
  end

  defp cast(f, _v) when f in @atom_fields, do: {:error, "#{f} must be a string"}
  defp cast(_f, v), do: {:ok, v}

  defp no_clash(name, manual) do
    if Map.has_key?(manual, name),
      do: {
        :error,
        # --- apply --------------------------------------------------------------------
        "a manual cron named #{inspect(name)} exists; the file never overwrites it. Rename the file entry, " <>
          "or delete the manual cron (delete_cron) so the file can manage it"
      },
      else: :ok
  end

  # B-55: check-in and command crons have no path for the edge to refuse.
  defp edge_deniable(%{kind: kind}) when kind in [:checkin, :command], do: :ok
  defp edge_deniable(%{public: true}), do: :ok

  defp edge_deniable(%{path: path}) do
    if is_binary(path) and HAProxyConfigSync.cron_deny_key("probe.invalid", path),
      do: :ok,
      else:
        {:error,
         "the public edge can't refuse path #{inspect(path)}; use a plain path, or public: true if it is meant to be public"}
  end

  defp changed_fields(row, attrs) do
    for f <- @file_fields, Map.get(row, f) != Map.get(attrs, f), do: f
  end

  defp validate_create(project, name, attrs) do
    params = attrs |> Map.put(:project_id, project.id) |> Map.put(:source, :file)
    cs = Ash.Changeset.for_create(Cron, :upsert, params, authorize?: false)
    if cs.valid?, do: {:create, name, params}, else: {:refuse, name, errors(cs)}
  end

  defp validate_update(name, row, attrs, fields) do
    cs = Ash.Changeset.for_update(row, :update, Map.delete(attrs, :name), authorize?: false)

    if cs.valid?,
      do: {:update, name, {row, Map.delete(attrs, :name), fields}},
      else: {:refuse, name, errors(cs)}
  end

  defp errors(cs), do: Enum.map_join(cs.errors, "; ", &Exception.message/1)

  # --- drift --------------------------------------------------------------------

  defp empty_report, do: %{created: [], updated: [], deleted: [], refused: []}

  defp apply_action(_pid, {:same, _name, _row}, report), do: report

  defp apply_action(_pid, {:refuse, name, reason}, report), do: push(report, :refused, {name, reason})

  defp apply_action(_pid, {:create, name, params}, report) do
    case Cron.upsert(params, authorize?: false) do
      {:ok, _} -> push(report, :created, name)
      {:error, e} -> push(report, :refused, {name, Exception.message(e)})
    end
  end

  defp apply_action(_pid, {:update, name, {row, attrs, _fields}}, report) do
    case Ash.update(row, attrs, action: :update, authorize?: false) do
      {:ok, _} -> push(report, :updated, name)
      {:error, e} -> push(report, :refused, {name, Exception.message(e)})
    end
  end

  defp apply_action(_pid, {:delete, name, row}, report) do
    case Ash.destroy(row, authorize?: false) do
      :ok -> push(report, :deleted, name)
      {:error, e} -> push(report, :refused, {name, "delete failed: #{Exception.message(e)}"})
    end
  end

  defp push(report, key, v), do: Map.update!(report, key, &[v | &1])

  defp sync_edge do
    if Application.get_env(:ops_center, :cron_edge_sync_on_change, true),
      do: Task.start(fn -> HAProxyConfigSync.sync_domain_maps() end)

    :ok
  end

  defp issue(_p, {:same, _, _}), do: []
  defp issue(p, {:refuse, name, reason}), do: [row(p, name, :refused, reason)]

  defp issue(p, {:create, name, _}), do: [row(p, name, :missing, "declared in the file, no row (sync not run or failed)")]

  defp issue(p, {:update, name, {_row, _attrs, fields}}),
    do: [row(p, name, :changed, "differs from the file: #{Enum.join(fields, ", ")}")]

  defp issue(p, {:delete, name, _}), do: [row(p, name, :extra, "file-managed, but the file no longer lists it")]

  defp row(p, name, issue, detail), do: %{project: p.slug, cron: name, issue: issue, detail: detail}
end
