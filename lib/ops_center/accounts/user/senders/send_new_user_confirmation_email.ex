defmodule OpsCenter.Accounts.User.Senders.SendNewUserConfirmationEmail do
  @moduledoc """
  Sends an email for a new user to confirm their email address via Postmark template.
  """

  use AshAuthentication.Sender
  use OpsCenterWeb, :verified_routes

  import Swoosh.Email

  alias OpsCenter.Mailer
  alias OpsCenter.Site

  @impl true
  def send(user, token, _) do
    confirm_url = url(~p"/confirm_new_user/#{token}")

    new()
    |> from(Site.mailer_from())
    |> to(to_string(user.email))
    |> put_provider_option(:template_alias, "email-confirmation")
    |> put_provider_option(:template_model, %{action_url: confirm_url})
    |> Mailer.deliver!()
  end
end
