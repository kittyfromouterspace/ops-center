defmodule OpsCenter.Agent.ProjectWebhook do
  @moduledoc """
  A project's own Discord webhook URL, kept in the encrypted secret store.

  A Discord webhook URL is a credential: the token is part of the path, and
  anyone holding the URL can post into the channel. It used to live in the
  plaintext `Project.discord_webhook_url` attribute, so every read of a project
  (the MCP `get_project_by_slug` tool, the mission settings page, logs of a
  project struct) carried it. It now lives in `Secret` as
  `service: <slug>, key: "discord_webhook_url"`, like the fleet default
  (`discord` / `DISCORD_WEBHOOK_OPS`, `DiscordNotifier.default_webhook_url/0`).

  The attribute is read only as a fallback for a project not yet migrated
  (`migrate_plaintext/0`), and every write clears it.

  Not bound into any VM env (no ContainerBinding), so storing it recomputes no
  config hash and restarts nothing.
  """

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Secret

  require Logger

  @key "discord_webhook_url"

  @doc "The secret key a project's webhook URL is stored under (service = project slug)."
  def secret_key, do: @key

  @doc "The project's webhook URL, or nil. Accepts a `Project` or a slug."
  @spec url(Project.t() | String.t()) :: String.t() | nil
  def url(%Project{slug: slug} = project), do: from_secret(slug) || present(project.discord_webhook_url)

  def url(slug) when is_binary(slug) do
    from_secret(slug) ||
      case Project.by_slug(slug, authorize?: false) do
        {:ok, %Project{} = project} -> present(project.discord_webhook_url)
        _ -> nil
      end
  end

  @doc "Is a webhook configured for the project (without returning it)?"
  @spec configured?(Project.t()) :: boolean()
  def configured?(project), do: not is_nil(url(project))

  @doc """
  Store `url` as the project's webhook (encrypted) and clear the plaintext
  attribute. A blank `url` removes it.
  """
  @spec put(Project.t(), String.t() | nil) :: :ok | {:error, term()}
  def put(%Project{} = project, url) do
    result =
      case present(url && String.trim(url)) do
        nil ->
          delete_secret(project.slug)

        url ->
          Secret.set_secret(project.slug, @key, url, "Discord webhook for #{project.slug}", authorize?: false)
      end

    with :ok <- ok(result) do
      clear_attribute(project)
    end
  end

  @doc """
  One-time move of every plaintext `Project.discord_webhook_url` into the
  secret store; clears the attribute. Idempotent. Returns the slugs moved.
  Never logs or returns a URL.
  """
  @spec migrate_plaintext() :: {:ok, [String.t()]} | {:error, term()}
  def migrate_plaintext do
    with {:ok, projects} <- Ash.read(Project, authorize?: false) do
      moved =
        for %Project{discord_webhook_url: url} = project <- projects,
            present(url) != nil,
            :ok <- [put(project, url)],
            do: project.slug

      Logger.info("ProjectWebhook: moved #{length(moved)} plaintext Discord webhook(s) into secrets: #{inspect(moved)}")

      {:ok, moved}
    end
  end

  defp from_secret(slug) do
    case Secret.get_by_service_and_key(slug, @key, authorize?: false, not_found_error?: false) do
      {:ok, %{encrypted_value: enc, is_active: true}} when is_binary(enc) ->
        case OpsCenter.Vault.decrypt(enc) do
          {:ok, url} -> present(url)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp delete_secret(slug) do
    case Secret.get_by_service_and_key(slug, @key, authorize?: false, not_found_error?: false) do
      {:ok, %Secret{} = secret} -> Secret.delete_secret(secret, authorize?: false)
      _ -> :ok
    end
  end

  defp clear_attribute(%Project{discord_webhook_url: nil}), do: :ok

  defp clear_attribute(project) do
    project
    |> Ash.Changeset.for_update(:update, %{discord_webhook_url: nil})
    |> Ash.update(authorize?: false)
    |> ok()
  end

  defp ok(:ok), do: :ok
  defp ok({:ok, _}), do: :ok
  defp ok({:error, _} = error), do: error

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_), do: nil
end
