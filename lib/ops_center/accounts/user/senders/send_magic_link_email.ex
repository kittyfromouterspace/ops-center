defmodule OpsCenter.Accounts.User.Senders.SendMagicLinkEmail do
  @moduledoc """
  Sends a magic link email.
  """

  use AshAuthentication.Sender
  use OpsCenterWeb, :verified_routes

  alias OpsCenter.Accounts.User.Senders.AuthEmail

  @impl true
  # B-5399: a deactivated account gets no sign-in link.
  def send(%{status: :deactivated}, _token, _), do: :ok

  def send(user_or_email, token, _) do
    email =
      case user_or_email do
        %{email: email} -> email
        email -> email
      end

    magic_link_url = url(~p"/magic_link/#{token}")

    email = to_string(email)

    email
    |> AuthEmail.build("magic-link", %{action_url: magic_link_url, email: email})
    |> AuthEmail.deliver_quietly("magic-link")
  end
end
