defmodule OpsCenter.Startup.ControlPlaneCleanup do
  @moduledoc """
  Runs idempotent control-plane cleanups once per release start.

  Currently:
    * `OpsCenter.ControlPlane.PruneOrphanedIntents.run/0` — drops
      decommissioned server names from `ProjectIntent.replica_servers`.
    * `OpsCenter.ControlPlane.SyncIntent` sweep — recomputes every
      project's `desired_config_hash` against the current EnvBuilder
      logic. When EnvBuilder's platform keys change (URL constants,
      cluster derivation) without any DB row changing, this sweep
      produces new hashes and the reconciler fires `apply_config` for
      stale replicas. B-016.

  Placed in the supervision tree **after** `MigrationRunner` (so the new
  schema is up) and before user-facing services, but flagged
  `:ignore` so it never holds up the boot.
  """

  use GenServer

  require Logger

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    Task.Supervisor.start_child(OpsCenter.TaskSupervisor, fn -> run_cleanups() end)
    :ignore
  rescue
    e ->
      Logger.warning("ControlPlaneCleanup init crashed: #{inspect(e)}")
      :ignore
  end

  defp run_cleanups do
    # B-011: route through the control-plane pool.
    OpsCenter.ControlPlane.activate_pool()

    case OpsCenter.ControlPlane.PruneOrphanedIntents.run() do
      {:ok, %{replica_entries_dropped: 0}} ->
        Logger.info("control-plane cleanup: nothing to prune")

      {:ok, summary} ->
        Logger.info("control-plane cleanup: #{inspect(summary)}")
    end

    # B-016: re-derive all desired_config_hashes against the current
    # EnvBuilder logic. Any hash that changed means a code-level env
    # change occurred; the reconciler will fire apply_config for the
    # affected replicas on its next tick.
    sync_all_intent_hashes()
  rescue
    e ->
      Logger.warning("control-plane cleanup failed: #{inspect(e)}")
  end

  defp sync_all_intent_hashes do
    alias OpsCenter.Ash.SafeRead
    alias OpsCenter.ControlPlane.SyncIntent
    alias OpsCenter.Domain.ProjectIntent

    case SafeRead.read(ProjectIntent, authorize?: false) do
      {:ok, intents} ->
        project_ids = intents |> Enum.map(& &1.project_id) |> Enum.uniq()
        Enum.each(project_ids, &SyncIntent.sync_for_project/1)

        Logger.info("control-plane cleanup: synced config hashes for #{length(project_ids)} projects")

      {:error, reason} ->
        Logger.warning("control-plane cleanup: config hash sync failed reason=#{inspect(reason)}")
    end
  end
end
