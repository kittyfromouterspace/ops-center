defmodule OpsCenter.Agent.Memory.Credentials do
  @moduledoc """
  Runtime credential callbacks for OpsCenter agent memory.

  Recollect owns no secrets. It calls this module at runtime, and this module
  resolves encrypted values from OpsCenter's `Secret` resource.
  """

  alias OpsCenter.Agent.Memory.Config
  alias OpsCenter.Domain.Secret

  require Logger

  @doc """
  Return Recollect embedding credentials or `:disabled`.

  Recollect currently supports OpenRouter for hosted embeddings. SettingsLive
  still exposes a provider field so unsupported values degrade to disabled
  memory instead of surprising the operator with a different provider.
  """
  def embedding do
    provider = get_secret("embedding_provider") || "openrouter"
    api_key = get_secret("embedding_api_key")

    cond do
      provider != "openrouter" ->
        :disabled

      blank?(api_key) ->
        :disabled

      true ->
        %{
          api_key: api_key,
          model: get_secret("embedding_model") || Config.default_embedding_model(),
          dimensions: Config.embedding_dimensions()
        }
    end
  end

  @doc "Small, secret-free status map for UI and health surfaces."
  def status do
    case embedding() do
      :disabled ->
        %{
          configured?: false,
          provider: get_secret("embedding_provider") || "openrouter",
          model: nil
        }

      %{model: model} ->
        %{configured?: true, provider: "openrouter", model: model}
    end
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_value), do: false

  defp get_secret(key) do
    case Secret.get_by_service_and_key("llm", key,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, nil} -> nil
      {:ok, secret} -> decrypt_secret(key, secret.encrypted_value)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp decrypt_secret(key, encrypted_value) do
    OpsCenter.Vault.decrypt!(encrypted_value)
  rescue
    error ->
      Logger.warning("Agent memory credential decrypt failed for llm/#{key}: #{Exception.message(error)}")

      nil
  end
end
