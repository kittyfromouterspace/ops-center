defmodule OpsCenter.Jobs.HeartbeatWatchdog do
  @moduledoc """
  Marks `ReplicaState` rows whose `last_heartbeat_at` is older than the
  configured threshold as `:down`.

  This is the only path in the system that promotes a replica to `:down`
  — the deploy path never sets it. The control loop is:

      VM running       → heartbeats land     → ReplicaState.health = :ok
      VM dies / hangs  → heartbeats stop     → watchdog promotes :down
      VM restarted     → heartbeats resume   → record_heartbeat upserts to :ok

  See `docs/future-architecture.md`.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.PubSub.Broadcaster

  require Logger

  # 30s is the watchdog grace window: 3x the 10s heartbeat cadence.
  @stale_after_seconds 30

  @impl Oban.Worker
  def perform(_job) do
    cutoff = DateTime.shift(DateTime.utc_now(), second: -@stale_after_seconds)

    all = Ash.read!(ReplicaState, authorize?: false)
    candidates = Enum.filter(all, &stale?(&1, cutoff))

    stale = Enum.reject(candidates, &(&1.health == :down))

    Enum.each(stale, &mark_down/1)

    if stale != [] do
      Logger.info("HeartbeatWatchdog: marked #{length(stale)} replica(s) :down")
    end

    :ok
  end

  defp stale?(%{last_heartbeat_at: nil}, _cutoff), do: true

  defp stale?(%{last_heartbeat_at: %DateTime{} = ts}, cutoff), do: DateTime.before?(ts, cutoff)

  defp mark_down(replica) do
    case replica
         |> Ash.Changeset.for_update(:update, %{health: :down}, authorize?: false)
         |> Ash.update() do
      {:ok, _} ->
        Broadcaster.broadcast(:replicas, %{
          event: :marked_down,
          project_id: replica.project_id,
          server_id: replica.server_id,
          replica_id: replica.id
        })

      {:error, reason} ->
        Logger.warning("HeartbeatWatchdog: update failed replica=#{replica.id} reason=#{inspect(reason)}")
    end
  end
end
