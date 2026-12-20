defmodule OpsCenter.Mailer.SecretStoreAdapter do
  @moduledoc """
  Sends through Brevo with credentials from the OpsCenter secret store.

  Used when the environment names no mail provider (see
  `OpsCenter.Mailer.Provider`). The secrets live under service `smtp`
  (Settings → Secrets):

    * `BREVO_API_KEY`: a Brevo API key; one restricted to sending is enough.
    * `MAIL_FROM_ADDRESS`: a sender Brevo accepts (a verified sender, or any
      address on an authenticated domain). `MAIL_FROM_ADDRESS` in the
      environment wins over it.

  They are read for every mail, so adding, rotating or deactivating a secret
  takes effect on all nodes without a restart. Without a key mail is off, as
  with `OpsCenter.Mailer.DisabledAdapter`. A key without a sender address, or
  a secret that cannot be read, is an error: mail is meant to work but cannot.
  Logs and errors name secrets, never their values.
  """
  use Swoosh.Adapter

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Mailer.DisabledAdapter
  alias Swoosh.Adapters.Brevo

  require Logger

  @service "smtp"

  @impl true
  def deliver(%Swoosh.Email{} = email, config) do
    with {:ok, key} <- fetch("BREVO_API_KEY"),
         {:ok, email} <- put_sender(email) do
      Brevo.deliver(email, Keyword.put(config, :api_key, key))
    else
      {:error, {:secret_missing, "BREVO_API_KEY"}} ->
        DisabledAdapter.deliver(email, config)

      {:error, reason} = error ->
        Logger.error("OpsCenter.Mailer: cannot send #{inspect(email.subject)}: #{inspect(reason)}")

        error
    end
  end

  # Keeps the display name the caller chose ("OpsCenter Alerts").
  defp put_sender(email) do
    if Application.get_env(:ops_center, :mailer_from) do
      {:ok, email}
    else
      with {:ok, address} <- fetch("MAIL_FROM_ADDRESS") do
        {name, _placeholder} = email.from
        {:ok, %{email | from: {name, address}}}
      end
    end
  end

  defp fetch(key) do
    case Secret.get_by_service_and_key(@service, key, authorize?: false, not_found_error?: false) do
      {:ok, %{is_active: true, encrypted_value: encrypted}} when not is_nil(encrypted) ->
        decrypt(key, encrypted)

      {:ok, _missing_or_inactive} ->
        {:error, {:secret_missing, key}}

      {:error, _error} ->
        {:error, {:secret_unreadable, key}}
    end
  end

  defp decrypt(key, encrypted) do
    with {:ok, value} when is_binary(value) <- OpsCenter.Vault.decrypt(encrypted),
         trimmed when trimmed != "" <- String.trim(value) do
      {:ok, trimmed}
    else
      "" -> {:error, {:secret_missing, key}}
      _ -> {:error, {:secret_unreadable, key}}
    end
  end
end
