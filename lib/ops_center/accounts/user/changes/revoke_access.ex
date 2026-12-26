defmodule OpsCenter.Accounts.User.Changes.RevokeAccess do
  @moduledoc """
  B-5399: after the action, revokes every credential of the user
  (`OpsCenter.Accounts.AccessRevocation`). If that fails the action fails, so
  an account is never shown as deactivated while a credential still works.
  """
  use Ash.Resource.Change

  alias OpsCenter.Accounts.AccessRevocation

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, user ->
      case AccessRevocation.revoke_all(user) do
        :ok -> {:ok, user}
        {:error, error} -> {:error, error}
      end
    end)
  end
end
