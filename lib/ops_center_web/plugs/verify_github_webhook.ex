defmodule OpsCenterWeb.Plugs.VerifyGitHubWebhook do
  @moduledoc """
  Plug that verifies GitHub webhook signatures using HMAC-SHA256.
  Supports both a global webhook secret and per-project secrets.

  1. Tries the global GITHUB_WEBHOOK_SECRET first. It may hold several
     comma-separated secrets (B-3077): during a rotation it carries
     `new,old`, so hooks still signing with the old one keep landing until
     every repo is switched over.
  2. If that fails, parses the payload to find the repository, looks up the
     project, and tries the project's stored webhook secret
  3. On success, assigns :webhook_project if verified via a project secret

  B-5295: between 1 and 2, the GitHub App's webhook secret
  (`github/app_webhook_secret`, stored by the manifest flow) is tried; a
  delivery it verifies is marked `:github_app_delivery`.
  """

  import Plug.Conn

  alias OpsCenter.Domain.Secret

  require Logger

  def init(opts), do: opts

  def call(conn, _opts) do
    raw_body = conn.private[:raw_body] || ""

    case get_req_header(conn, "x-hub-signature-256") do
      [signature] ->
        # Try global secret first
        cond do
          Enum.any?(global_secrets(), &verify_with_secret(raw_body, signature, &1)) ->
            conn

          # B-5295: the GitHub App's webhook covers every repo it is installed on
          verify_with_secret(raw_body, signature, app_webhook_secret()) ->
            assign(conn, :github_app_delivery, true)

          true ->
            # Try per-project secret
            verify_per_project(conn, raw_body, signature)
        end

      [] ->
        Logger.warning("GitHub webhook missing signature header")

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, Jason.encode!(%{error: "Missing signature"}))
        |> halt()
    end
  end

  defp verify_per_project(conn, raw_body, signature) do
    # Parse the JSON body to find the repository
    with {:ok, payload} <- Jason.decode(raw_body),
         repo_full_name when is_binary(repo_full_name) <-
           get_in(payload, ["repository", "full_name"]),
         {:ok, project} <- find_project_by_repo(repo_full_name),
         {:ok, webhook_secret} <- load_project_webhook_secret(project.slug),
         true <- verify_with_secret(raw_body, signature, webhook_secret) do
      assign(conn, :webhook_project, project)
    else
      {:error, :not_found} ->
        Logger.warning("GitHub webhook: no project found for repo or no webhook secret stored")
        reject_webhook(conn)

      {:error, :decrypt_failed} ->
        Logger.error("GitHub webhook: stored webhook secret failed to decrypt — check CLOAK_KEY")
        reject_webhook(conn)

      false ->
        Logger.warning("GitHub webhook: signature mismatch — webhook secret on GitHub doesn't match stored secret")

        reject_webhook(conn)

      _ ->
        Logger.warning("GitHub webhook: signature verification failed (tried global and per-project)")

        reject_webhook(conn)
    end
  end

  defp reject_webhook(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(401, Jason.encode!(%{error: "Invalid signature"}))
    |> halt()
  end

  defp verify_with_secret(_raw_body, _signature, nil), do: false
  defp verify_with_secret(_raw_body, _signature, ""), do: false

  defp verify_with_secret(raw_body, signature, secret) do
    expected =
      "sha256=" <>
        (:hmac |> :crypto.mac(:sha256, secret, raw_body) |> Base.encode16(case: :lower))

    Plug.Crypto.secure_compare(expected, signature)
  end

  @doc false
  def global_secrets(value \\ Application.get_env(:ops_center, :github_webhook_secret))

  def global_secrets(value) when is_binary(value) do
    value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  def global_secrets(_), do: []

  defp app_webhook_secret do
    case Secret.get_by_service_and_key("github", "app_webhook_secret",
           # authz: HMAC verification itself; runs before any actor exists
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{encrypted_value: encrypted, is_active: true}} when not is_nil(encrypted) ->
        case OpsCenter.Vault.decrypt(encrypted) do
          {:ok, value} when is_binary(value) -> value
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  # B-24: shared with the controller; matches git@ and https repo URLs too.
  defp find_project_by_repo(repo_full_name) do
    case OpsCenter.Infrastructure.GitHubProvisioner.project_for_repo(repo_full_name) do
      nil -> {:error, :not_found}
      project -> {:ok, project}
    end
  end

  defp load_project_webhook_secret(project_slug) do
    case Secret.get_by_service_and_key(
           project_slug,
           "github_webhook_secret",
           # authz: HMAC verification itself; runs before any actor exists
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{encrypted_value: encrypted, is_active: true}} when not is_nil(encrypted) ->
        case OpsCenter.Vault.decrypt(encrypted) do
          {:ok, value} when is_binary(value) -> {:ok, value}
          _ -> {:error, :decrypt_failed}
        end

      _ ->
        {:error, :not_found}
    end
  end
end
