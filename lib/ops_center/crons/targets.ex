defmodule OpsCenter.Crons.Targets do
  @moduledoc """
  B-21: the replicas a cron run may be sent to, best first.

  The same selection `OpsCenter.Jobs.HealthChecker` probes: a `ReplicaState`
  with an `observed_ip`, a heartbeat at most `@fresh_s` old, and a placement
  that serves HTTP (`Placements.http_serving?/3`, placement over project).
  Freshest heartbeat first, across every host, so a host that is down simply
  has no fresh replicas.
  """

  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Jobs.HealthChecker

  require Ash.Query

  @fresh_s 300

  @type target :: %{ip: String.t(), port: pos_integer(), server_name: String.t() | nil}

  @spec for_project(map(), DateTime.t()) :: [target()]
  def for_project(project, now \\ DateTime.utc_now()) do
    servers = Map.new(Ash.read!(Server, authorize?: false), &{&1.id, &1.name})

    ReplicaState
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&fresh_with_ip?(&1, now))
    |> Enum.filter(&HealthChecker.http_serving?(project, &1, servers))
    |> Enum.sort_by(&DateTime.to_unix(&1.last_heartbeat_at, :microsecond), :desc)
    |> Enum.uniq_by(& &1.observed_ip)
    |> Enum.map(
      &%{
        ip: &1.observed_ip,
        port: project.port || 4000,
        server_name: Map.get(servers, &1.server_id)
      }
    )
  end

  defp fresh_with_ip?(%{observed_ip: ip, last_heartbeat_at: %DateTime{} = at}, now) when is_binary(ip) and ip != "",
    do: DateTime.diff(now, at, :second) <= @fresh_s

  defp fresh_with_ip?(_, _), do: false
end
