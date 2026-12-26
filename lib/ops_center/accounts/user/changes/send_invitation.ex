defmodule OpsCenter.Accounts.User.Changes.SendInvitation do
  @moduledoc """
  B-5405: after the action, mints a password reset token for the user and
  mails it as an invitation. The link opens the "choose a password" page;
  `reset_password_with_token` confirms the address, and the token is revoked
  when it is used.

  If the mail cannot be delivered the action fails, so `invite` creates no
  account that nobody was told about.
  """
  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidChanges
  alias AshAuthentication.Info
  alias AshAuthentication.Strategy.Password
  alias OpsCenter.Accounts.User.Senders.SendInvitationEmail

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, user ->
      strategy = Info.strategy!(user.__struct__, :password)

      with {:ok, token} <- Password.reset_token_for(strategy, user),
           :ok <- SendInvitationEmail.send(user, token, strategy: strategy) do
        {:ok, user}
      else
        _ ->
          {:error, InvalidChanges.exception(fields: [:email], message: "the invitation could not be sent")}
      end
    end)
  end
end
