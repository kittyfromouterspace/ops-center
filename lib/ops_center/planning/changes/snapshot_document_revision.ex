defmodule OpsCenter.Planning.Changes.SnapshotDocumentRevision do
  @moduledoc """
  Before a `Planning.Document` update, snapshot the prior body/title into a
  `DocumentRevision` (B-295). Captures the *pre-change* state from the data on
  the changeset, written in `after_action` so the snapshot persists only if the
  update commits. Best-effort: a failed snapshot never fails the edit.
  """

  use Ash.Resource.Change

  alias OpsCenter.Planning.DocumentRevision

  require Logger

  @impl true
  def change(changeset, _opts, context) do
    prior_body = Ash.Changeset.get_data(changeset, :body)
    prior_title = Ash.Changeset.get_data(changeset, :title)
    actor_id = actor_id(context)

    Ash.Changeset.after_action(changeset, fn _changeset, doc ->
      attrs = %{
        document_id: doc.id,
        actor_id: actor_id,
        prior_body: prior_body,
        prior_title: prior_title
      }

      case DocumentRevision.create(attrs, authorize?: false) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.error("SnapshotDocumentRevision: #{doc.path}: #{inspect(reason)}")
      end

      {:ok, doc}
    end)
  end

  defp actor_id(%{actor: %{id: id}}) when is_binary(id), do: id
  defp actor_id(_), do: nil
end
