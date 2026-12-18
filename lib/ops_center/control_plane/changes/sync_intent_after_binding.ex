defmodule OpsCenter.ControlPlane.Changes.SyncIntentAfterBinding do
  @moduledoc """
  Ash `after_action` change: after a `ContainerBinding` create/update/destroy
  commits, recompute the parent project's `desired_config_hash`.
  """

  use Ash.Resource.Change

  alias OpsCenter.ControlPlane.SyncIntent
  alias OpsCenter.Domain.Project

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, binding ->
      # Prefer the relationship id (populated by SetProjectIdFromSlug on
      # create/update). Fall back to slug resolution so a legacy row with a
      # null project_id — or a destroy of one before the B-074 backfill —
      # still triggers the desired_config_hash recompute instead of silently
      # no-op'ing (the 2026-06-03 cafemanager foot-gun).
      case binding.project_id || project_id_from_slug(binding.project_slug) do
        nil -> :ok
        project_id -> SyncIntent.sync_for_project(project_id)
      end

      {:ok, binding}
    end)
  end

  defp project_id_from_slug(slug) when is_binary(slug) and slug != "" do
    case Project.by_slug(slug, authorize?: false, not_found_error?: false) do
      {:ok, %Project{id: id}} -> id
      _ -> nil
    end
  end

  defp project_id_from_slug(_), do: nil
end
