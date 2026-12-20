defmodule OpsCenter.Mailer.Provider do
  @moduledoc """
  Chooses the transactional mail provider from the environment.

  Called from `config/runtime.exs` with `System.get_env()`:

    * `BREVO_API_KEY`: send through Brevo (`Swoosh.Adapters.Brevo`). Needs
      `MAIL_FROM_ADDRESS`, a sender verified in the Brevo account.
    * `POSTMARK_SERVER_TOKEN`: send through Postmark.
    * neither: the key and sender come from the secret store
      (`OpsCenter.Mailer.SecretStoreAdapter`); with no key there either, mail
      is off and the installation still boots.
    * `MAIL_PROVIDER` (`brevo`, `postmark` or `none`): picks one explicitly.
      Required when both keys are set. `none` turns mail off, whatever the
      secret store holds.
    * `MAIL_FROM_ADDRESS` and optionally `MAIL_FROM_NAME` (default
      "OpsCenter"): the From of every mail, see `OpsCenter.Site.mailer_from/0`.

  Empty values count as unset. A configuration that cannot work raises
  `ArgumentError` at boot; messages name variables, never their values.
  """

  alias OpsCenter.Mailer.DisabledAdapter
  alias OpsCenter.Mailer.SecretStoreAdapter

  @providers ~w(brevo postmark none)
  @default_from_name "OpsCenter"

  @type result :: %{mailer: keyword(), from: {String.t(), String.t()} | nil}

  @spec from_env(%{optional(String.t()) => String.t()}) :: result()
  def from_env(env) when is_map(env) do
    from = sender(env)
    %{mailer: mailer(choose(env), env, from), from: from}
  end

  defp choose(env) do
    brevo? = present(env, "BREVO_API_KEY") != nil
    postmark? = present(env, "POSTMARK_SERVER_TOKEN") != nil

    case present(env, "MAIL_PROVIDER") do
      nil when brevo? and postmark? ->
        raise ArgumentError,
              "both BREVO_API_KEY and POSTMARK_SERVER_TOKEN are set: " <>
                "set MAIL_PROVIDER to brevo or postmark"

      nil when brevo? ->
        :brevo

      nil when postmark? ->
        :postmark

      nil ->
        :secret_store

      name ->
        explicit(String.downcase(name))
    end
  end

  defp explicit(name) when name in @providers, do: String.to_existing_atom(name)

  defp explicit(_name) do
    raise ArgumentError, "MAIL_PROVIDER must be one of: #{Enum.join(@providers, ", ")}"
  end

  defp mailer(:secret_store, _env, _from), do: [adapter: SecretStoreAdapter]
  defp mailer(:none, _env, _from), do: [adapter: DisabledAdapter]

  defp mailer(:postmark, env, _from) do
    [adapter: Swoosh.Adapters.Postmark, api_key: required(env, "POSTMARK_SERVER_TOKEN")]
  end

  defp mailer(:brevo, env, from) do
    key = required(env, "BREVO_API_KEY")

    if from == nil do
      raise ArgumentError,
            "Brevo needs MAIL_FROM_ADDRESS: a sender address verified in the Brevo account"
    end

    [adapter: Swoosh.Adapters.Brevo, api_key: key]
  end

  defp sender(env) do
    case present(env, "MAIL_FROM_ADDRESS") do
      nil ->
        nil

      address ->
        if !(address =~ ~r/^[^@\s]+@[^@\s]+\.[^@\s]+$/) do
          raise ArgumentError, "MAIL_FROM_ADDRESS is not an email address"
        end

        {present(env, "MAIL_FROM_NAME") || @default_from_name, address}
    end
  end

  defp required(env, var) do
    present(env, var) || raise ArgumentError, "MAIL_PROVIDER needs #{var} to be set"
  end

  defp present(env, var) do
    case Map.get(env, var) do
      value when value in [nil, ""] -> nil
      value -> String.trim(value)
    end
  end
end
