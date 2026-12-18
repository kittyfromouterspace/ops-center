defmodule OpsCenter.Changes.DisconnectApiSockets do
  @moduledoc """
  B-3023: after a credential row is revoked, force-close that user's live
  API sockets by broadcasting to `OpsCenterWeb.ApiSocket` id topic.

  Implemented as an atomic-capable `Ash.Resource.Change` (rather than a DSL
  `after_action`) so revocation stays an atomic UPDATE and the existing bulk
  revocation paths keep working:

    * `User.reject_user` bulk-revokes API keys;
    * `AshAuthentication.Oauth2Server.Token.revoke` bulk-revokes a whole
      refresh-token chain and cannot be changed here.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, opts, _context), do: add_hook(changeset, opts)

  @impl true
  def atomic(changeset, opts, _context), do: {:ok, add_hook(changeset, opts)}

  defp add_hook(changeset, opts) do
    field = Keyword.fetch!(opts, :user_id_field)

    Ash.Changeset.after_action(changeset, fn _changeset, record ->
      OpsCenterWeb.ApiSocket.disconnect_user(Map.get(record, field))
      {:ok, record}
    end)
  end
end
