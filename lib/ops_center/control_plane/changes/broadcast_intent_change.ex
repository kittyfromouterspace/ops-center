defmodule OpsCenter.ControlPlane.Changes.BroadcastIntentChange do
  @moduledoc """
  Ash `after_action` change: after a `ProjectIntent` create/update commits,
  broadcast on the `:intents` PubSub topic so the reconciler loop can
  react immediately. See `docs/future-architecture.md`.
  """

  use Ash.Resource.Change

  alias OpsCenter.PubSub.Broadcaster

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, intent ->
      Broadcaster.broadcast(:intents, %{
        event: :intent_changed,
        project_id: intent.project_id,
        intent_id: intent.id,
        paused: intent.paused
      })

      {:ok, intent}
    end)
  end
end
