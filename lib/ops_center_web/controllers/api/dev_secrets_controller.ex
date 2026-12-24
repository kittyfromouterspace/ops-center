defmodule OpsCenterWeb.Api.DevSecretsController do
  @moduledoc """
  B-19: `POST /api/internal/dev-secrets/:slug` — one project's DEV secrets
  for the coding agent, while it codes on that project.

      → 200 {"project": slug, "env": {"KEY": "value"}, "skipped": ["bad key"]}
        (Cache-Control: no-store)

  Only the active secrets of the service `dev/<slug>` are returned. Never a
  production service, the project's bindings, or another project's set: the
  agent runs code it wrote and code from PRs, so production credentials
  there would be exposed (owner decision 2026-12-23). Keys that are not env
  var names are skipped and named.

  Auth: ONLY a `:dev_secrets_reader` grant carrying `:read_dev_secrets`
  (`OPS_CENTER_DEV_SECRETS_GRANT`, delivered to projects with
  `"DEV_SECRETS" => "enabled"`). The shared `INTERNAL_API_TOKEN` is refused.
  404 for an unknown project, 403 for a platform project, 429 past 30
  fetches a minute per grant.

  Audit: one `OperatorAction` (`:dev_secrets_fetched`) per fetch naming the
  grant's subject and the key NAMES. Logs carry the same. Never a value.
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Secret

  require Ash.Query
  require Logger

  @per_minute 30
  @env_name ~r/\A[A-Z][A-Z0-9_]{0,127}\z/

  def create(conn, %{"slug" => slug}) do
    case conn.assigns[:internal_grant] do
      %{grant_type: :dev_secrets_reader, capabilities: caps} = grant ->
        if :read_dev_secrets in (caps || []),
          do: limited(conn, slug, grant),
          else: forbidden(conn, grant.subject)

      %{subject: subject} ->
        forbidden(conn, subject)

      nil ->
        forbidden(conn, "shared-bearer")
    end
  end

  defp limited(conn, slug, grant) do
    case rate(grant) do
      :allow ->
        fetch(conn, slug, grant)

      {:deny, retry_ms} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(max(div(retry_ms, 1000), 1)))
        |> put_status(429)
        |> json(%{error: "rate_limited"})
    end
  end

  defp rate(grant) do
    if Application.get_env(:ops_center, :disable_rate_limit, false) do
      :allow
    else
      case OpsCenter.RateLimiter.hit("rl:dev_secrets:grant:#{grant.id}", 60_000, @per_minute) do
        {:allow, _} -> :allow
        {:deny, retry_ms} -> {:deny, retry_ms}
      end
    end
  end

  defp fetch(conn, slug, grant) do
    # authz: caller holds a :dev_secrets_reader grant with :read_dev_secrets (checked in create/2); the read only resolves the slug
    case Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one(authorize?: false) do
      {:ok, nil} ->
        conn |> put_status(404) |> json(%{error: "unknown_project"})

      {:ok, %{system: true}} ->
        conn |> put_status(403) |> json(%{error: "platform_project"})

      {:ok, project} ->
        {env, skipped} = dev_set(slug)
        keys = env |> Map.keys() |> Enum.sort()
        audit(project, grant, keys)

        Logger.info("dev secrets fetched for #{slug} by #{grant.subject}: keys=#{Enum.join(keys, ",")}")

        conn
        |> put_resp_header("cache-control", "no-store")
        |> json(%{project: slug, env: env, skipped: skipped})

      {:error, _} ->
        conn |> put_status(503) |> json(%{error: "unavailable"})
    end
  end

  defp dev_set(slug) do
    service = "dev/#{slug}"

    Secret
    |> Ash.Query.filter(service == ^service and is_active == true)
    # authz: :dev_secrets_reader grant checked in create/2; the filter pins the dev/<slug> service, never a production one
    |> Ash.read!(authorize?: false)
    |> Enum.reduce({%{}, []}, fn secret, {env, skipped} ->
      with true <- Regex.match?(@env_name, secret.key),
           {:ok, value} <- OpsCenter.Vault.decrypt(secret.encrypted_value) do
        {Map.put(env, secret.key, value), skipped}
      else
        _ -> {env, [secret.key | skipped]}
      end
    end)
    |> then(fn {env, skipped} -> {env, Enum.sort(skipped)} end)
  end

  defp audit(project, grant, keys) do
    reason = "dev secrets fetched by #{grant.subject}: #{Enum.join(keys, ", ")}"

    # authz: system-written audit row for a grant-authenticated fetch; there is no user actor
    case OperatorAction.record(:dev_secrets_fetched, project.id, nil, nil, reason, nil, authorize?: false) do
      {:ok, row} ->
        # authz: completes the audit row written just above
        OperatorAction.update_outcome(row, :ok, nil, authorize?: false)

      {:error, e} ->
        Logger.warning("dev secrets audit row failed for #{project.slug}: #{inspect(e)}")
    end
  end

  defp forbidden(conn, who) do
    Logger.warning("dev secrets refused for #{who}")
    conn |> put_status(403) |> json(%{error: "forbidden"})
  end
end
