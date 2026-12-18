defmodule OpsCenter.LogAnalysis.ContextBuilder do
  @moduledoc """
  Builds rich stack context around a log finding.

  When a rule detects a problem, this module gathers surrounding state:
  - Project info and recent deployment
  - Server health for the project's replicas
  - Active alerts for the same scope
  - Recent error/warning logs from the same service (wider window)
  - Current system metrics
  - Database replication status

  The assembled context is stored on the `LogFinding` and formatted
  by `DiagnosticFormat` into agent-actionable output.
  """

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.VictoriaLogs.Client, as: VictoriaLogs

  require Ash.Query

  @doc """
  Build full stack context for a finding scoped to a project slug.
  Returns a map suitable for JSON storage in `LogFinding.stack_context`.
  """
  def build_context(scope_key, evidence, metadata \\ %{}) do
    context = %{
      scope: scope_key,
      gathered_at: DateTime.utc_now(),
      project: project_info(scope_key),
      servers: server_health(scope_key),
      alerts: active_alerts(scope_key),
      recent_deploys: recent_deploys(scope_key),
      surrounding_logs: surrounding_logs(scope_key, evidence),
      db_status: db_status()
    }

    Map.merge(context, additional_context(metadata))
  end

  @doc "Build context for a host-scoped finding (no project)."
  def build_host_context(host, evidence, metadata \\ %{}) do
    Map.merge(
      %{
        scope: host,
        gathered_at: DateTime.utc_now(),
        host: host_info(host),
        alerts: active_alerts(nil),
        surrounding_logs: surrounding_logs(nil, evidence),
        db_status: db_status()
      },
      additional_context(metadata)
    )
  end

  defp project_info(slug) do
    with {:ok, projects} <-
           Ash.read(Project, action: :by_slug, arguments: %{slug: slug}, authorize?: false),
         [project] <- projects do
      intent =
        case Ash.read(ProjectIntent,
               action: :by_project,
               arguments: %{project_id: project.id},
               authorize?: false
             ) do
          {:ok, [intent]} -> intent
          _ -> nil
        end

      %{
        name: project.name,
        slug: project.slug,
        desired_version: intent && short_hash(intent.desired_version),
        desired_source_ref: intent && intent.desired_source_ref,
        paused: intent && intent.paused,
        replica_servers: intent && intent.replica_servers
      }
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp server_health(nil), do: []

  defp server_health(slug) do
    with {:ok, projects} <-
           Ash.read(Project, action: :by_slug, arguments: %{slug: slug}, authorize?: false),
         [project] <- projects do
      ReplicaState
      |> Ash.Query.filter(project_id == ^project.id)
      |> Ash.read(authorize?: false)
      |> case do
        {:ok, replicas} ->
          Enum.map(replicas, fn r ->
            %{
              server: r.server_name,
              health: r.health,
              observed_version: short_hash(r.observed_version),
              last_heartbeat: r.last_heartbeat_at
            }
          end)

        _ ->
          []
      end
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  defp active_alerts(nil) do
    case Ash.read(Alert, action: :active, authorize?: false) do
      {:ok, alerts} -> Enum.map(alerts, &alert_summary/1)
      _ -> []
    end
  rescue
    _ -> []
  end

  defp active_alerts(scope_key) do
    Alert
    |> Ash.Query.filter(service_name == ^scope_key and status == :active)
    |> Ash.Query.limit(5)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, alerts} -> Enum.map(alerts, &alert_summary/1)
      _ -> []
    end
  rescue
    _ -> []
  end

  defp alert_summary(alert) do
    %{
      type: alert.alert_type,
      severity: alert.severity,
      message: alert.message,
      first_failed_at: alert.first_failed_at
    }
  end

  defp recent_deploys(nil), do: []

  defp recent_deploys(slug) do
    with {:ok, projects} <-
           Ash.read(Project, action: :by_slug, arguments: %{slug: slug}, authorize?: false),
         [project] <- projects do
      OpsCenter.Domain.SwapAttempt
      |> Ash.Query.filter(project_id == ^project.id)
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(3)
      |> Ash.read(authorize?: false)
      |> case do
        {:ok, attempts} ->
          Enum.map(attempts, fn a ->
            %{
              target_version: short_hash(a.target_version),
              phase: a.phase,
              outcome: a.outcome,
              started_at: a.started_at
            }
          end)

        _ ->
          []
      end
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  defp surrounding_logs(nil, _evidence), do: []

  defp surrounding_logs(scope_key, evidence) do
    service_query = "(service:#{scope_key} OR app_name:#{scope_key})"
    level_query = "(level:error OR level:warning)"

    query = "#{service_query} AND #{level_query}"

    {:ok, entries, _errors} = VictoriaLogs.query_cluster(query, start: "30m", limit: 20)
    evidence_times = evidence_times(evidence)

    entries
    |> Enum.reject(fn entry ->
      entry["_time"] in evidence_times
    end)
    |> Enum.take(10)
    |> Enum.map(&log_summary/1)

    # (the old `_ -> []` catch-all was unreachable: query_cluster/2 is spec'd
    # to only return {:ok, entries, errors} — Elixir 1.20's type system flags
    # the fallthrough as dead; genuine transport failures hit the rescue below)
  rescue
    _ -> []
  end

  defp evidence_times(evidence) do
    MapSet.new(evidence, & &1["_time"])
  end

  defp log_summary(entry) do
    %{
      time: entry["_time"],
      level: entry["level"],
      message: truncate(entry["_msg"], 200),
      host: entry["host"]
    }
  end

  defp host_info(host) do
    Server
    |> Ash.Query.filter(name == ^host)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [server]} ->
        %{
          name: server.name,
          status: server.status,
          ip_address: server.ip_address
        }

      _ ->
        %{name: host, status: :unknown}
    end
  rescue
    _ -> %{name: host, status: :unknown}
  end

  defp db_status do
    case OpsCenter.Infrastructure.PostgresMonitor.list_databases() do
      {:ok, dbs} when dbs != [] ->
        %{leader_present: true, database_count: length(dbs)}

      _ ->
        :unknown
    end
  rescue
    _ -> :unknown
  end

  defp additional_context(metadata) when is_map(metadata) do
    Map.take(metadata, ["rule_specific", "error_pattern", "count", "baseline"])
  end

  defp additional_context(_), do: %{}

  defp short_hash(nil), do: nil

  defp short_hash(hash) when is_binary(hash) and byte_size(hash) > 12 do
    String.slice(hash, 0..11)
  end

  defp short_hash(hash), do: hash

  defp truncate(nil, _len), do: ""

  defp truncate(str, len) when byte_size(str) > len do
    String.slice(str, 0, len) <> "..."
  end

  defp truncate(str, _len), do: str
end
