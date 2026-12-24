defmodule OpsCenter.ControlPlane.Changes.SyncCronFileOnVersion do
  @moduledoc """
  B-43: when a project's `desired_version` changes (promotion, repin,
  rollback), enqueue `OpsCenter.Jobs.CronFileSync` so the new version's
  `.opscenter/cron.yml` becomes the project's file-managed crons. Runs after
  the intent write commits; a failure to enqueue is logged, never fails the
  intent write (the /drift panel shows a sync that did not happen).
  """
  use Ash.Resource.Change

  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    if Application.get_env(:ops_center, :cron_file_sync_on_intent, true) and
         Ash.Changeset.changing_attribute?(changeset, :desired_version) do
      Ash.Changeset.after_action(changeset, fn _cs, intent ->
        if is_binary(intent.desired_version), do: enqueue(intent.project_id)
        {:ok, intent}
      end)
    else
      changeset
    end
  end

  defp enqueue(project_id) do
    case Oban.insert(OpsCenter.Jobs.CronFileSync.job(project_id)) do
      {:ok, _} -> :ok
      {:error, e} -> Logger.warning("CronFileSync not enqueued for #{project_id}: #{inspect(e)}")
    end
  rescue
    e -> Logger.warning("CronFileSync not enqueued for #{project_id}: #{Exception.message(e)}")
  end
end
