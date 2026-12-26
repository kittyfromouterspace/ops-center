defmodule OpsCenter.Accounts.User.Senders.AuthEmail do
  @moduledoc """
  Builds the sign-in mails (password reset, magic link, confirmation).

  Postmark renders them from templates stored in the Postmark account. Every
  other provider gets a subject and body from here: without them Brevo rejects
  the mail.
  """
  import Swoosh.Email

  alias OpsCenter.Mailer
  alias OpsCenter.Site

  require Logger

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

  # Mails that have no template in a Postmark account. They are sent with
  # subject and body through every provider, so a deployment does not have to
  # create a template before the feature works.
  @without_template ~w(invitation)

  @spec build(String.t(), String.t(), map()) :: Swoosh.Email.t()
  def build(to, template, %{action_url: url} = model)
      when is_map_key(@content, template) or template in @without_template do
    email = new() |> from(Site.mailer_from()) |> to(to)

    if postmark?() and template not in @without_template do
      email
      |> put_provider_option(:template_alias, template)
      |> put_provider_option(:template_model, model)
    else
      {subject, intro, note} = content(template, model)

      email
      |> subject(subject)
      |> text_body("#{intro}\n\n#{url}\n\n#{note}\n\n--\nOpsCenter\n#{Site.public_url()}\n")
      |> html_body(link_markup(intro, url, note))
    end
  end

  # B-5405. Draft wording, for the owner's review.
  defp content("invitation", model) do
    {"You have been invited to OpsCenter",
     "An administrator created an OpsCenter account for this address. Use this link to choose your password:",
     "The link works once and is valid for #{model[:valid_for] || "a limited time"}. " <>
       "If you do not expect this, ignore this mail."}
  end

  defp content(template, _model), do: Map.fetch!(@content, template)

  @doc """
  Delivers a sign-in mail and reports the outcome without raising.

  AshAuthentication matches `:ok` on what a sender returns, so the delivery
  metadata must not leak out of here (B-5406). A failure is logged with the
  provider's reason only: the recipient is personal data and the link carries
  the token.
  """
  @spec deliver(Swoosh.Email.t(), String.t()) :: :ok | {:error, :delivery_failed}
  def deliver(%Swoosh.Email{} = email, template) do
    case Mailer.deliver(email) do
      {:ok, _metadata} ->
        :ok

      {:error, reason} ->
        Logger.error("Sign-in mail delivery failed (#{template}): #{inspect(reason)}")
        {:error, :delivery_failed}
    end
  end

  @doc """
  Delivers a mail that answers a request from a visitor who is not signed in
  (password reset, magic link). Always `:ok`: an error only for addresses that
  have an account would tell the visitor which addresses those are. The
  operator finds a failed delivery in the log.
  """
  @spec deliver_quietly(Swoosh.Email.t(), String.t()) :: :ok
  def deliver_quietly(%Swoosh.Email{} = email, template) do
    _ = deliver(email, template)
    :ok
  end

  defp postmark? do
    :ops_center
    |> Application.get_env(Mailer, [])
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
