defmodule OpsCenter.Accounts.User.Senders.AuthEmail do
  @moduledoc """
  Builds the sign-in mails (password reset, magic link, confirmation).

  Postmark renders them from templates stored in the Postmark account. Every
  other provider gets a subject and body from here: without them Brevo rejects
  the mail.
  """
  import Swoosh.Email

  alias OpsCenter.Site

  @content %{
    "password-reset" =>
      {"Reset your OpsCenter password", "Use this link to choose a new password:",
       "If you did not ask for this, ignore this mail: your password stays the same."},
    "magic-link" =>
      {"Your OpsCenter sign-in link", "Use this link to sign in:", "If you did not ask for this, ignore this mail."},
    "email-confirmation" =>
      {"Confirm your OpsCenter email address", "Use this link to confirm your email address:",
       "If you do not expect this, ignore this mail."}
  }

  @spec build(String.t(), String.t(), map()) :: Swoosh.Email.t()
  def build(to, template, %{action_url: url} = model) when is_map_key(@content, template) do
    email = new() |> from(Site.mailer_from()) |> to(to)

    if postmark?() do
      email
      |> put_provider_option(:template_alias, template)
      |> put_provider_option(:template_model, model)
    else
      {subject, intro, note} = Map.fetch!(@content, template)

      email
      |> subject(subject)
      |> text_body("#{intro}\n\n#{url}\n\n#{note}\n\n--\nOpsCenter\n#{Site.public_url()}\n")
      |> html_body(link_markup(intro, url, note))
    end
  end

  defp postmark? do
    :ops_center
    |> Application.get_env(OpsCenter.Mailer, [])
    |> Keyword.get(:adapter) == Swoosh.Adapters.Postmark
  end

  defp link_markup(intro, url, note) do
    href = Plug.HTML.html_escape(url)

    """
    <p>#{intro}</p>
    <p><a href="#{href}">#{href}</a></p>
    <p>#{note}</p>
    <p>OpsCenter</p>
    """
  end
end
