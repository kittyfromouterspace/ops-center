defmodule OpsCenter.Accounts.User.Senders.SendPasswordResetEmail do
  @moduledoc """
  Sends a password reset email via Postmark template.
  """

  use AshAuthentication.Sender
  use OpsCenterWeb, :verified_routes

  import Swoosh.Email

  alias OpsCenter.Mailer
  alias OpsCenter.Site

  @impl true
  def send(user, token, _) do
    reset_url = url(~p"/password-reset/#{token}")

    new()
    |> from(Site.mailer_from())
    |> to(to_string(user.email))
    |> put_provider_option(:template_alias, "password-reset")
    |> put_provider_option(:template_model, %{action_url: reset_url})
    |> Mailer.deliver!()
  end
end
