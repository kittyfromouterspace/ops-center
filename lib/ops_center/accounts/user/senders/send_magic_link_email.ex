defmodule OpsCenter.Accounts.User.Senders.SendMagicLinkEmail do
  @moduledoc """
  Sends a magic link email via Postmark template.
  """

  use AshAuthentication.Sender
  use OpsCenterWeb, :verified_routes

  import Swoosh.Email

  alias OpsCenter.Mailer
  alias OpsCenter.Site

  @impl true
  def send(user_or_email, token, _) do
    email =
      case user_or_email do
        %{email: email} -> email
        email -> email
      end

    magic_link_url = url(~p"/magic_link/#{token}")

    new()
    |> from(Site.mailer_from())
    |> to(to_string(email))
    |> put_provider_option(:template_alias, "magic-link")
    |> put_provider_option(:template_model, %{
      action_url: magic_link_url,
      email: to_string(email)
    })
    |> Mailer.deliver!()
  end
end
