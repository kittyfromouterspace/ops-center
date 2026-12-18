defmodule OpsCenter.ControlPlane.Changes.SyncIntentAfterSecret do
  @moduledoc """
  Ash `after_action` change: after a `Secret` create/update commits, find
  every project with an active `ContainerBinding` referencing that secret
  and recompute each project's `desired_config_hash`.
  """

  use Ash.Resource.Change

  alias OpsCenter.ControlPlane.SyncIntent

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, secret ->
      SyncIntent.sync_for_secret(secret.service, secret.key)
      {:ok, secret}
    end)
  end
end
