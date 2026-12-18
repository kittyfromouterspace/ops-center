defmodule OpsCenter.Planning.Changes.ManageProjectMembership do
  @moduledoc """
  Relates a `BacklogItem` to fleet `Project` rows by slug (B-298).

  Reads the `:project_slugs` argument and manages the `:projects` many-to-many.
  Only runs when the argument is provided, so an `:update` that omits it leaves
  membership untouched (it does not wipe links). Unknown slugs are ignored
  (`on_no_match: :ignore`) — a ticket tagged with a product that has no Project
  row simply gets no link, no error.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.get_argument(changeset, :project_slugs) do
      nil ->
        changeset

      slugs when is_list(slugs) ->
        Ash.Changeset.manage_relationship(
          changeset,
          :projects,
          slugs,
          on_lookup: :relate,
          on_no_match: :ignore,
          on_match: :ignore,
          on_missing: :unrelate,
          use_identities: [:unique_slug],
          value_is_key: :slug
        )
    end
  end
end
