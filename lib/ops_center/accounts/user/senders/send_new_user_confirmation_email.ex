defmodule OpsCenter.Accounts.User.Senders.SendNewUserConfirmationEmail do
  @moduledoc """
  Sends an email for a new user to confirm their email address.
  """

  use AshAuthentication.Sender
  use OpsCenterWeb, :verified_routes

  alias OpsCenter.Accounts.User.Senders.AuthEmail

  # B-5405: an invited operator gets the invitation (a choose-your-password
  # link, which also confirms the address), not a second mail.
  @impl true
  def send(user, token, opts) do
    case opts[:changeset] do
      %{action: %{name: :invite}} -> :ok
      _ -> deliver(user, token)
    end
  end

  defp deliver(user, token) do
    confirm_url = url(~p"/confirm_new_user/#{token}")

    user.email
    |> to_string()
    |> AuthEmail.build("email-confirmation", %{action_url: confirm_url})
    |> AuthEmail.deliver("email-confirmation")
  end
end
