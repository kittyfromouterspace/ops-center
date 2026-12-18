defmodule OpsCenter.ControlPlane.Changes.SetProjectIdFromSlug do
  @moduledoc """
  Ash change: populate `ContainerBinding.project_id` from `project_slug`
  when it is missing.

  Operator-facing callers (the secrets LiveView, B-062 config editing)
  create bindings by `project_slug` only, leaving the `belongs_to :project`
  relationship null. A binding with a null `project_id` is invisible to
  every config-surface code path that keys on it:

    * `SyncIntentAfterBinding` guards on `binding.project_id` → the
      `desired_config_hash` recompute never fires on create.
    * `SyncIntent.sync_for_secret` maps bindings to `project_id` and
      rejects nils → a secret rotation skips the binding too.
    * `ConfigHash.bindings_canonical` filters `project_id == ^project.id`
      → the binding is excluded from the hash even if a recompute runs.

  Net effect (B-074, 2026-06-03 cafemanager VAULT_ENCRYPTION_KEY): the env
  var is delivered on a full redeploy (EnvBuilder resolves bindings by
  slug) but the reconciler never auto-dispatches `apply_config`, because
  the hash never moved. Populating `project_id` at the source closes all
  three paths at once; the relationship is never null by construction.

  Runs before `SyncIntentAfterBinding` so the after_action sees the
  resolved id.
  """

  use Ash.Resource.Change

  alias OpsCenter.Domain.Project

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :project_id) do
      nil ->
        changeset
        |> Ash.Changeset.get_attribute(:project_slug)
        |> resolve_project_id()
        |> case do
          {:ok, id} -> Ash.Changeset.force_change_attribute(changeset, :project_id, id)
          :error -> changeset
        end

      _present ->
        changeset
    end
  end

  defp resolve_project_id(slug) when is_binary(slug) and slug != "" do
    case Project.by_slug(slug, authorize?: false, not_found_error?: false) do
      {:ok, %Project{id: id}} -> {:ok, id}
      _ -> :error
    end
  end

  defp resolve_project_id(_), do: :error
end
