defmodule OpsCenter.ControlPlane.ReplicaCpu do
  @moduledoc """
  B-1546: a replica's recent host-charged CPU rate, from `replica_usage_samples`.

  This is the one app-liveness signal that survives the app's death.
  `app_last_heartbeat_at` and the in-VM verdict (`app_status`) are both posted BY
  the app, so a killed app (an in-guest OOM, a boot that dies in `runtime.exs`)
  freezes them at their last values — and a dead app can never report
  "degraded". The Fusebox pump keeps charging the VM's cgroup CPU regardless, and
  `SampleReplicaUsage` records it once a minute for as long as the pump
  heartbeat is fresh.

  It separates the two things a stale app clock can mean. Measured on example_app
  on 2026-09-14: busy placements burned 2.2-4.8 cores; ingest/build/compute,
  dead in a 401 boot loop, idled at 0.04-0.05 cores for eleven hours with
  `app_status: "ok"`.

  The rate is `nil` — never "idle" — when it cannot be judged: samples spanning
  less than `@min_span_seconds`, or a counter that went DOWN inside the window
  (the VM was recreated into a fresh cgroup). `idle?/1` is false for `nil`, so
  every caller fails closed to its pre-B-1546 behaviour.
  """

  alias OpsCenter.Domain.ReplicaUsageSample

  require Ash.Query
  require Logger

  @window_seconds 900
  # Ten one-minute samples: long enough that one boot of a crash-looping VM
  # cannot read as sustained work.
  @min_span_seconds 600
  # Busy measured >= 2.2 cores, dead <= 0.05. A quarter core sits far from both.
  # An app merely idle between jobs also reads idle, which is harmless: callers
  # only ask when the app clock is ALREADY silent, and an idle app has no reason
  # to miss a heartbeat.
  @idle_cores 0.25

  @type key :: {Ecto.UUID.t(), Ecto.UUID.t(), String.t()}

  @doc "Average cores over the window for one replica, or nil when it can't be judged."
  @spec recent_cores(Ecto.UUID.t(), Ecto.UUID.t(), String.t() | nil, keyword()) :: float() | nil
  def recent_cores(project_id, server_id, placement_name, opts \\ []) do
    key = {project_id, server_id, placement_name || "default"}
    [key] |> recent_cores_by_key(opts) |> Map.get(key)
  end

  @doc "Batch form, one query: `%{key => cores | nil}` for every requested key."
  @spec recent_cores_by_key([key()], keyword()) :: %{key() => float() | nil}
  def recent_cores_by_key(keys, opts \\ [])

  def recent_cores_by_key([], _opts), do: %{}

  def recent_cores_by_key(keys, opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    cutoff = DateTime.shift(now, second: -window_seconds())
    project_ids = keys |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    by_key =
      ReplicaUsageSample
      |> Ash.Query.filter(project_id in ^project_ids and sampled_at >= ^cutoff and sampled_at <= ^now)
      |> Ash.read!(authorize?: false)
      |> Enum.group_by(&{&1.project_id, &1.server_id, &1.placement_name || "default"})

    Map.new(keys, fn key -> {key, by_key |> Map.get(key, []) |> cores_from()} end)
  rescue
    e ->
      Logger.warning("ReplicaCpu: usage sample read failed: #{Exception.message(e)}")
      Map.new(keys, &{&1, nil})
  end

  @doc """
  Pure core: average cores across the samples of ONE replica, or nil when the
  span is too short or the cumulative counter reset. Public so tests need no DB.
  """
  @spec cores_from([map()]) :: float() | nil
  def cores_from(rows) do
    points =
      rows
      |> Enum.filter(&is_integer(&1.cgroup_cpu_usage_usec))
      |> Enum.sort_by(& &1.sampled_at, DateTime)
      |> Enum.map(&{&1.sampled_at, &1.cgroup_cpu_usage_usec})

    with [{first_at, first_usec} | _] <- points,
         {last_at, last_usec} = List.last(points),
         span when span >= @min_span_seconds <- DateTime.diff(last_at, first_at, :second),
         true <- monotonic?(points) do
      (last_usec - first_usec) / 1_000_000 / span
    else
      _ -> nil
    end
  end

  @doc "True only on positive evidence of idleness — nil (no evidence) is never idle."
  @spec idle?(float() | nil) :: boolean()
  def idle?(cores) when is_number(cores), do: cores < idle_cores()
  def idle?(_cores), do: false

  defp monotonic?(points) do
    points
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [{_, a}, {_, b}] -> b >= a end)
  end

  defp window_seconds, do: Application.get_env(:ops_center, :replica_cpu_window_seconds, @window_seconds)

  defp idle_cores, do: Application.get_env(:ops_center, :heartbeat_idle_cpu_cores, @idle_cores)
end
