defmodule OpsCenter.Accounts.User.Validations.KeepsAnAdmin do
  @moduledoc """
  B-5399: an action that would take the admin role or the active status from
  the last active admin is refused, so an instance cannot lock itself out.

  The check reads the other admins without a lock; two admins removing each
  other in the same instant could both pass. The instance is recovered from
  the release console in that case.
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidChanges
  alias OpsCenter.Accounts.User

  require Ash.Query

  @impl true
  def validate(changeset, _opts, _context) do
    user = changeset.data

    if active_admin?(user) and loses_admin?(changeset) and not other_active_admin?(user) do
      {:error, InvalidChanges.exception(message: "This is the last active admin. Make someone else an admin first")}
    else
      :ok
    end
  end

  defp active_admin?(user), do: user.status == :active and user.platform_role == :admin

  defp loses_admin?(changeset) do
    Ash.Changeset.get_attribute(changeset, :platform_role) != :admin or
      Ash.Changeset.get_attribute(changeset, :status) != :active
  end

  defp other_active_admin?(user) do
    User
    |> Ash.Query.filter(id != ^user.id and status == :active and platform_role == :admin)
    |> Ash.exists?(authorize?: false)
  end
end
