defmodule OpsCenter.ControlPlane.Changes.SyncIntentAfterProject do
  @moduledoc """
  Ash `after_action` change: after a `Project` mutation commits, recompute
  and upsert the project's `desired_config_hash` on its `ProjectIntent`.

  No-op if the project has no intent row (intents are created explicitly).
  Errors are logged inside `SyncIntent`, never raised — the project
  mutation must not roll back because the sync hit a glitch.
  """

  use Ash.Resource.Change

  alias OpsCenter.ControlPlane.SyncIntent

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, project ->
      SyncIntent.sync_for_project(project.id)
      {:ok, project}
    end)
  end
end
