defmodule OpsCenter.Planning.Changes.WritePageComment do
  @moduledoc """
  Writes the `:commented` activity for a comment made on the ticket page (B-78).

  Unlike `LogBacklogActivity`, a failed write fails the action: there the row
  records something else that happened, here the comment is all there is.

  `metadata["via"] == "page"` marks it as written by the signed-in person, and
  `metadata["asked_user_id"]` names who is asked. Nothing else sets them.
  """

  use Ash.Resource.Change

  alias OpsCenter.Planning.BacklogActivity

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_action(changeset, fn changeset, item ->
      attrs = %{
        backlog_item_id: item.id,
        actor_id: context.actor && context.actor.id,
        action: :commented,
        summary: Ash.Changeset.get_argument(changeset, :comment),
        metadata: metadata(Ash.Changeset.get_argument(changeset, :ask_user_id))
      }

      with {:ok, _activity} <- BacklogActivity.create(attrs, authorize?: false), do: {:ok, item}
    end)
  end

  defp metadata(nil), do: %{"via" => "page"}
  defp metadata(user_id), do: %{"via" => "page", "asked_user_id" => user_id}
end
