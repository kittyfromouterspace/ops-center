defmodule OpsCenter.Accounts.User.Senders.AuthEmail do
  @moduledoc """
  Builds the sign-in mails (password reset, sign-in link, confirmation,
  invitation) from one template (B-5407): the name as a header, one sentence,
  one button with the link, the link written out, a note, and the address of
  this instance. A text part says the same.

  Every provider gets subject and body from here. Postmark used to render
  three of these mails from templates stored in the Postmark account, so a
  deployment on Postmark looked different from one on any other provider and
  could not be changed from this repository; those template aliases are no
  longer used.

  The header is text, not an image: mail programs block remote images, an
  instance is often not reachable from where the mail is read, and the logo is
  an SVG, which the common mail programs do not show.

  All wording here is a draft for the owner's review.
  """
  import Swoosh.Email

  alias OpsCenter.Mailer
  alias OpsCenter.Site

  require Logger

  # {subject, sentence, button, note}
  @content %{
    "password-reset" =>
      {"Reset your OpsCenter password", "Use this link to choose a new password:", "Choose a new password",
       "If you did not ask for this, ignore this mail: your password stays the same."},
    "magic-link" =>
      {"Your OpsCenter sign-in link", "Use this link to sign in:", "Sign in",
       "If you did not ask for this, ignore this mail."},
    "email-confirmation" =>
      {"Confirm your OpsCenter email address", "Use this link to confirm your email address:", "Confirm email address",
       "If you do not expect this, ignore this mail."}
  }

  @templates ["invitation" | Map.keys(@content)]

  @spec build(String.t(), String.t(), map()) :: Swoosh.Email.t()
  def build(to, template, %{action_url: url} = model) when template in @templates do
    {subject, intro, button, note} = content(template, model)
    instance = instance_url(url)

    new()
    |> from(Site.mailer_from())
    |> to(to)
    |> subject(subject)
    |> text_body("OpsCenter\n\n#{intro}\n\n#{url}\n\n#{note}\n\n--\nOpsCenter\n#{instance}\n")
    |> html_body(html_part(subject, intro, button, url, note, instance))
  end

  # B-5405. Draft wording, for the owner's review.
  defp content("invitation", model) do
    {"You have been invited to OpsCenter",
     "An administrator created an OpsCenter account for this address. Use this link to choose your password:",
     "Choose your password",
     "The link works once and is valid for #{model[:valid_for] || "a limited time"}. " <>
       "If you do not expect this, ignore this mail."}
  end

  defp content(template, _model), do: Map.fetch!(@content, template)

  # The address of this instance as the link in the mail has it, so the footer
  # and the link never disagree. A link without a host (not expected) falls
  # back to the configured public address.
  defp instance_url(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port}
      when is_binary(scheme) and is_binary(host) and host != "" ->
        URI.to_string(%URI{scheme: scheme, host: host, port: port})

      _ ->
        Site.public_url()
    end
  end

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

  @font "font-family:-apple-system,'Segoe UI',Roboto,Helvetica,Arial,sans-serif"

  # Inline styles only: mail programs drop style sheets. Every value that is
  # not a constant of this module is escaped.
  defp html_part(subject, intro, button, url, note, instance) do
    href = escape(url)

    """
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>#{escape(subject)}</title>
      </head>
      <body style="margin:0;padding:24px 12px;background-color:#eef1f4;#{@font};color:#1f2933;">
        <div style="max-width:480px;margin:0 auto;background-color:#ffffff;border:1px solid #d5dbe1;border-radius:6px;">
          <div id="mail-header" style="padding:20px 32px;background-color:#0f172a;border-radius:6px 6px 0 0;color:#67e8f9;font-size:20px;font-weight:700;letter-spacing:1px;">OpsCenter</div>
          <div style="padding:28px 32px 8px 32px;font-size:15px;line-height:1.5;">
            <p style="margin:0 0 20px 0;">#{escape(intro)}</p>
            <p style="margin:0 0 24px 0;">
              <a href="#{href}" style="display:inline-block;padding:12px 24px;background-color:#0e7490;border-radius:4px;color:#ffffff;font-weight:600;text-decoration:none;">#{escape(button)}</a>
            </p>
            <p style="margin:0 0 6px 0;font-size:13px;color:#52606d;">If the button does not work, copy this address into your browser:</p>
            <p style="margin:0 0 20px 0;font-size:13px;word-break:break-all;"><a href="#{href}" style="color:#0e7490;">#{href}</a></p>
            <p style="margin:0 0 20px 0;font-size:13px;color:#52606d;">#{escape(note)}</p>
          </div>
          <div id="mail-footer" style="padding:16px 32px;border-top:1px solid #d5dbe1;font-size:12px;color:#7b8794;">OpsCenter<br>#{escape(instance)}</div>
        </div>
      </body>
    </html>
    """
  end

  defp escape(value), do: value |> to_string() |> Plug.HTML.html_escape()
end
