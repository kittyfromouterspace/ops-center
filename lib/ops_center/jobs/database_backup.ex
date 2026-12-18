defmodule OpsCenter.Jobs.DatabaseBackup do
  @moduledoc """
  Oban job that checks backup status from the database host.

  The actual backups run on the host via systemd timer (db-backup.timer).
  This job reads the status and records it in OpsCenter's database for
  the UI to display. It can also trigger a manual backup if needed.
  """

  use Oban.Worker, queue: :backups, max_attempts: 3, unique: [period: 3600]

  alias OpsCenter.Infrastructure.BackupManager
  alias OpsCenter.PubSub.Broadcaster

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case Map.get(args, "action", "check_status") do
      "trigger" ->
        Logger.info("Triggering manual backup via host SSH")
        BackupManager.trigger_backup()

      _ ->
        Logger.info("Checking backup status from host")
        check_and_record_status()
    end
  end

  defp check_and_record_status do
    case BackupManager.get_host_status() do
      {:ok, status} ->
        Logger.info("Host backup status: #{inspect(status)}")

        Broadcaster.broadcast(:backups, %{
          event: :status_check,
          data: status,
          timestamp: DateTime.utc_now()
        })

        {:ok, status}

      {:error, reason} ->
        Logger.warning("Failed to read host backup status: #{inspect(reason)}")
        {:error, reason}
    end
  end
end
