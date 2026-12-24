defmodule OpsCenterWeb.Api.GitHubTokenController do
  @moduledoc """
  B-54: `POST /api/internal/github-token` — a GitHub token for the Agents
  add-on, minted from OpsCenter's own GitHub App and narrowed to one
  repository and the permissions asked for (`GitHubToken.scoped/2`).

      {"repo": "owner/name", "permissions": {"statuses": "write"}}
      → 200 {"token": "...", "expires_at": "..."}   (Cache-Control: no-store)

  Auth: ONLY a `:github_token_minter` capability grant carrying
  `:mint_github_token` (`OPS_CENTER_GITHUB_TOKEN_GRANT`, delivered by
  EnvBuilder to projects with `"GITHUB_MINT" => "enabled"`; B-5306 renamed
  it from `GITHUB_TOKEN_MINT`, which still works). The shared
  `INTERNAL_API_TOKEN` every VM holds is refused with 403.

  Errors: 400 for a malformed repo or a permission outside the allowlist, 403
  for a repo outside the installation's account or one no project uses, 409 when the installation hasn't granted a permission (`permission`
  names it) or OpsCenter isn't in
  App mode (an OAuth token can't be narrowed), 502 when GitHub refuses the
  mint (for example the App lacks the permission).

  Logged: the grant's subject, the repo and the permissions. Never the token
  or the bearer.
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.Infrastructure.GitHubToken

  require Logger

  def create(conn, params) do
    case conn.assigns[:internal_grant] do
      %{grant_type: :github_token_minter, capabilities: caps} = grant ->
        if :mint_github_token in (caps || []),
          do: mint(conn, params, grant),
          else: forbidden(conn, grant.subject)

      %{subject: subject} ->
        forbidden(conn, subject)

      nil ->
        forbidden(conn, "shared-bearer")
    end
  end

  defp mint(conn, params, grant) do
    repo = params["repo"]
    perms = params["permissions"]

    case GitHubToken.scoped(repo, if(is_map(perms), do: perms, else: %{})) do
      {:ok, %{token: token, expires_at: at}} ->
        Logger.info("GitHub token minted for #{grant.subject}: repo=#{inspect(repo)} permissions=#{describe(perms)}")

        conn
        |> put_resp_header("cache-control", "no-store")
        |> json(%{token: token, expires_at: DateTime.to_iso8601(at)})

      {:error, reason} ->
        {status, code} = error(reason)

        Logger.warning(
          "GitHub token refused for #{grant.subject}: repo=#{inspect(repo)} " <>
            "permissions=#{describe(perms)} reason=#{code}"
        )

        conn |> put_status(status) |> json(Map.merge(%{error: code}, detail(reason)))
    end
  end

  defp error(:bad_repo), do: {400, "bad_repo"}
  defp error(:no_permissions), do: {400, "no_permissions"}
  defp error({:permission_not_allowed, _}), do: {400, "permission_not_allowed"}
  defp error({:bad_permission_level, _}), do: {400, "bad_permission_level"}
  defp error(:repo_not_in_installation), do: {403, "repo_not_in_installation"}
  defp error(:repo_not_managed), do: {403, "repo_not_managed"}
  defp error(:not_app_mode), do: {409, "not_app_mode"}
  defp error(:installation_account_unknown), do: {409, "installation_account_unknown"}
  defp error({:permission_not_granted, _}), do: {409, "permission_not_granted"}
  defp error(_), do: {502, "mint_failed"}

  # the one allowlisted permission name, so the caller knows what to ask for
  defp detail({:permission_not_granted, k}), do: %{permission: k}
  defp detail(_), do: %{}

  # Caller-supplied: inspect, so a nested value can't crash the log line and
  # a newline in a key can't forge one (B-54 review).
  defp describe(perms) when is_map(perms), do: inspect(perms, limit: 10, printable_limit: 200)

  defp describe(_), do: "none"

  defp forbidden(conn, subject) do
    Logger.warning("GitHub token: refused mint for credential #{subject}")

    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: "requires a github_token_minter capability grant"})
  end
end
