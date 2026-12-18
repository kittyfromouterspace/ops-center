defmodule OpsCenter.Jobs.MeiliReplicationTick do
  @moduledoc """
  Drives the sharded Meilisearch build→serve cadence per tick (Oban cron `*/2`).

  Two independently-gated cadences, each a no-op until its flag flips:

    * `transport_once/0` — B-279 quiesce + ZFS-incremental shard transport
      (`:transport_enabled`): build box → serving hosts' recv-bases, watermark-gated.
    * `activate_once/0` — B-280 cooperative rolling restart-import activation
      (`:activation_enabled`): turn a delivered set live, one host at a time,
      zero search downtime.

  (The legacy B-195 doc-count clone-adopt cadence `replicate_once/0` was retired
  in B-281 once the sharded path served.)

  Wiring both here makes the cutover a pure config flip — no deploy. Each step is
  best-effort and isolated: a failure in one is logged and never blocks the other
  or crashes the job. Observation (`IndexReplicaState`) stays owned by
  `MeilisearchSyncCheck` (single writer); this job only acts.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.ControlPlane.MeiliReplication

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    run(:transport, &MeiliReplication.transport_once/0)
    run(:activate, &MeiliReplication.activate_once/0)
    :ok
  end

  # Each cadence self-gates (returns `{:ok, :disabled}` / `{:ok, :no_*}` while
  # dark). Isolated so one cadence's failure never blocks the others (manifest §1.2).
  defp run(name, fun) do
    case fun.() do
      {:ok, :disabled} ->
        :ok

      {:ok, :no_targets} ->
        :ok

      {:ok, summary} ->
        Logger.info("MeiliReplicationTick[#{name}]: #{inspect(summary)}")

      {:error, reason} ->
        Logger.warning("MeiliReplicationTick[#{name}] failed: #{inspect(reason)}")
    end
  rescue
    e -> Logger.warning("MeiliReplicationTick[#{name}] raised: #{Exception.message(e)}")
  end
end
