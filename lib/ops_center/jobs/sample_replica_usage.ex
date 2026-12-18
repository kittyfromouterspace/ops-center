defmodule OpsCenter.Jobs.SampleReplicaUsage do
  @moduledoc """
  B-670 (epic B-668): snapshot every live replica's host-charged cgroup counters
  into `replica_usage_samples` once per minute.

  Runs on the Oban leader only (`Oban.Peers.Global`, config.exs), so exactly one
  sample per (replica, minute) is written cluster-wide — the "≤1/min per replica"
  bound with no in-memory throttle and no cost on the heartbeat hot path (the
  worker reads the already-persisted `replica_states` snapshot rather than
  intercepting heartbeats). See `OpsCenter.Domain.ReplicaUsageSample` for why this
  is preferred over the ticket's PubSub-subscriber sketch.

  Only replicas that (a) heartbeated within `@fresh_seconds` and (b) actually
  carry cgroup data are sampled. A stopped/stalled VM's `replica_states` row
  persists with frozen cgroup counters (the pump stops writing but never clears);
  sampling it every minute would pad the month with duplicate flat samples —
  harmless for the cumulative deltas (MAX-MIN over a flat run is 0) but it would
  drag the memory average toward a dead VM's last value. Freshness-gating keeps
  the series to VMs that are genuinely running.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.ReplicaUsageSample

  require Ash.Query
  require Logger

  # Two missed heartbeat intervals of headroom (heartbeats are ~10s; the
  # watchdog marks :down at ~2×). A replica quiet longer than this is treated as
  # gone and not sampled.
  @fresh_seconds 180

  @impl Oban.Worker
  def perform(_job) do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    cutoff = DateTime.shift(now, second: -@fresh_seconds)

    replicas =
      ReplicaState
      |> Ash.Query.filter(not is_nil(cgroup_cpu_usage_usec) and last_heartbeat_at >= ^cutoff)
      |> Ash.read!(authorize?: false)

    sampled = Enum.count(replicas, &sample(&1, now))

    if sampled > 0 do
      Logger.debug("SampleReplicaUsage: recorded #{sampled} usage sample(s) at #{now}")
    end

    :ok
  end

  # Returns true when a row was written, false on failure — so the caller can
  # count successes. A single bad replica must never abort the whole tick.
  defp sample(replica, sampled_at) do
    attrs = %{
      project_id: replica.project_id,
      server_id: replica.server_id,
      placement_name: replica.placement_name,
      sampled_at: sampled_at,
      cgroup_cpu_usage_usec: replica.cgroup_cpu_usage_usec,
      cgroup_mem_used_mb: replica.cgroup_mem_used_mb,
      cgroup_mem_anon_mb: replica.cgroup_mem_anon_mb,
      cgroup_mem_peak_mb: replica.cgroup_mem_peak_mb,
      cgroup_io_read_bytes: replica.cgroup_io_read_bytes,
      cgroup_io_write_bytes: replica.cgroup_io_write_bytes,
      cgroup_oom_kill: replica.cgroup_oom_kill,
      # B-2745: PSI pressure rides the snapshot — the anomaly detector's
      # history (replica_states holds only the current values).
      psi_cpu_some_avg10: replica.psi_cpu_some_avg10,
      psi_mem_some_avg10: replica.psi_mem_some_avg10,
      psi_io_some_avg10: replica.psi_io_some_avg10
    }

    case ReplicaUsageSample.create(attrs, authorize?: false) do
      {:ok, _} ->
        true

      {:error, reason} ->
        Logger.warning("SampleReplicaUsage: sample failed for replica #{replica.id}: #{inspect(reason)}")

        false
    end
  rescue
    e ->
      Logger.warning("SampleReplicaUsage: sample crashed for replica #{replica.id}: #{inspect(e)}")

      false
  end
end
