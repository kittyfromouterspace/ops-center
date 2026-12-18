defmodule OpsCenter.Planning.Changes.LogBacklogActivity do
  @moduledoc """
  Writes one `BacklogActivity` row after a `BacklogItem` lifecycle action (B-288).

  Used by `:create` (`action: :filed`), `:update` (`:updated`), and the
  ship/supersede/defer/reopen/comment actions. The verb is fixed per action via
  the `:action` opt; the narrative comes from the changeset's `:summary`
  argument (where the action declares one); the actor comes from context.

  Deliberately NOT attached to `:upsert` — the importer (B-287) runs that in
  bulk and must not spam the audit trail.
  """

  use Ash.Resource.Change

  alias OpsCenter.Planning.BacklogActivity

  require Logger

  @impl true
  def change(changeset, opts, context) do
    action = Keyword.fetch!(opts, :action)
    actor_id = actor_id(context)

    Ash.Changeset.after_action(changeset, fn changeset, item ->
      attrs = %{
        backlog_item_id: item.id,
        actor_id: actor_id,
        action: action,
        summary: Ash.Changeset.get_argument(changeset, :summary),
        metadata: metadata(changeset, item)
      }

      case BacklogActivity.create(attrs, authorize?: false) do
        {:ok, _} ->
          {:ok, item}

        {:error, reason} ->
          # Audit is best-effort: never fail the lifecycle transition because the
          # activity row couldn't be written. Surface it loudly instead.
          Logger.error("LogBacklogActivity: #{item.number} #{action} not recorded: #{inspect(reason)}")

          {:ok, item}
      end
    end)
  end

  defp actor_id(%{actor: %{id: id}}) when is_binary(id), do: id
  defp actor_id(_), do: nil

  # Capture superseded_by on the :superseded verb so the trail is self-contained.
  defp metadata(changeset, _item) do
    case Ash.Changeset.get_argument(changeset, :superseded_by) do
      nil -> %{}
      target -> %{"superseded_by" => target}
    end
  end
end
