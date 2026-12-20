defmodule OpsCenter.Accounts.User.Senders.SendNewUserConfirmationEmail do
  @moduledoc """
  Sends an email for a new user to confirm their email address.
  """

  use AshAuthentication.Sender
  use OpsCenterWeb, :verified_routes

  alias OpsCenter.Accounts.User.Senders.AuthEmail
  alias OpsCenter.Mailer

  @impl true
  def send(user, token, _) do
    confirm_url = url(~p"/confirm_new_user/#{token}")

    user.email
    |> to_string()
    |> AuthEmail.build("email-confirmation", %{action_url: confirm_url})
    |> Mailer.deliver!()
  end
end
