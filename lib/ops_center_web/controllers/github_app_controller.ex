defmodule OpsCenterWeb.GitHubAppController do
  @moduledoc """
  B-5294: register OpsCenter's GitHub App from a manifest, then adopt its
  installation. Admin only, every step.

  * `new` seeds a one-time state in the session and renders a page whose
    button posts the manifest to GitHub. Only this response widens the CSP
    `form-action` to github.com; the page needs no script.
  * `created` is GitHub's redirect back. GET callbacks are not covered by the
    browser CSRF token, so the session-bound state (constant-time compare,
    ten minutes, consumed once) is the anti-CSRF boundary. The code is then
    converted and the browser goes on to install the app.
  * `installed` is GitHub's setup redirect. The installation is adopted only
    when GitHub lists it as this app's, so the parameter cannot point
    OpsCenter at someone else's installation.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Infrastructure.GitHubApp
  alias OpsCenterWeb.Plugs.SecurityHeaders

  require Logger

  @state_key :github_app_state
  @state_max_age_seconds 600

  plug :require_admin

  # The page is built from escaped values only (page/4 escapes every
  # interpolation); it is HTML on purpose, so the form can post to GitHub.
  # sobelow_skip ["XSS.SendResp", "XSS.ContentType"]
  def new(conn, params) do
    org = params |> Map.get("org", "") |> String.trim()
    name = params |> Map.get("name", "") |> String.trim() |> default_name()

    case GitHubApp.new_app_url(org) do
      {:ok, url} ->
        state = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
        manifest = base_url() |> GitHubApp.manifest(name) |> Jason.encode!()

        conn
        |> put_session(@state_key, %{value: state, at: System.system_time(:second)})
        |> put_resp_header("content-security-policy", SecurityHeaders.csp(["https://github.com"]))
        |> put_resp_content_type("text/html")
        |> send_resp(200, page(url <> "?state=" <> state, manifest, name, org))

      {:error, :bad_org} ->
        conn
        |> put_flash(:error, "That is not a GitHub organisation login.")
        |> redirect(to: "/settings")
    end
  end

  def created(conn, %{"code" => code, "state" => state}) when is_binary(code) do
    if state_valid?(conn, state) do
      conn = delete_session(conn, @state_key)

      case GitHubApp.convert(code) do
        {:ok, %{slug: slug}} ->
          redirect(conn, external: GitHubApp.install_url(slug))

        {:error, reason} ->
          Logger.warning("GitHub App: manifest conversion failed: #{inspect(reason)}")

          conn
          |> put_flash(
            :error,
            "GitHub did not accept the app registration (#{inspect(reason)}). Start again."
          )
          |> redirect(to: "/settings")
      end
    else
      Logger.warning("GitHub App: state validation failed (missing, expired, mismatched or replayed)")

      conn
      |> delete_session(@state_key)
      |> put_flash(:error, "GitHub App state mismatch: start again from Settings.")
      |> redirect(to: "/settings")
    end
  end

  def created(conn, _params) do
    conn
    |> put_flash(:error, "GitHub App state mismatch: start again from Settings.")
    |> redirect(to: "/settings")
  end

  def installed(conn, params) do
    case GitHubApp.adopt_installation(Map.get(params, "installation_id")) do
      {:ok, %{account: account}} ->
        conn
        |> put_flash(:info, "GitHub App installed on #{account}.")
        |> redirect(to: "/settings")

      {:error, reason} ->
        Logger.warning("GitHub App: installation not adopted: #{inspect(reason)}")

        conn
        |> put_flash(
          :error,
          "This GitHub App installation could not be adopted (#{inspect(reason)})."
        )
        |> redirect(to: "/settings")
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  defp require_admin(conn, _opts) do
    case conn.assigns[:current_user] do
      %{platform_role: :admin} ->
        conn

      _ ->
        conn
        |> put_flash(:error, "GitHub App setup requires an authenticated admin.")
        |> redirect(to: "/sign-in")
        |> halt()
    end
  end

  defp state_valid?(conn, state) when is_binary(state) do
    case get_session(conn, @state_key) do
      %{value: stored, at: at} when is_binary(stored) and is_integer(at) ->
        System.system_time(:second) - at <= @state_max_age_seconds and
          Plug.Crypto.secure_compare(stored, state)

      _ ->
        false
    end
  end

  defp state_valid?(_conn, _state), do: false

  defp base_url do
    host =
      Application.get_env(:ops_center, OpsCenterWeb.Endpoint)[:url][:host] ||
        OpsCenter.Site.public_host()

    "https://#{host}"
  end

  defp default_name(""), do: "OpsCenter " <> (base_url() |> URI.parse() |> Map.get(:host, ""))
  defp default_name(name), do: name

  defp page(action, manifest, name, org) do
    e = &(&1 |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string())
    target = if org == "", do: "your GitHub account", else: "the GitHub organisation #{org}"

    """
    <!DOCTYPE html>
    <html lang="en">
    <head><meta charset="utf-8"><title>Create GitHub App</title></head>
    <body style="font-family: sans-serif; max-width: 40rem; margin: 3rem auto;">
      <h1>Create the GitHub App</h1>
      <p>GitHub will ask you to confirm a private app named <strong>#{e.(name)}</strong>
      for #{e.(target)}. It can read code, manage deploy keys, webhooks and branch
      protection, and write issues, only on the repositories you install it on.</p>
      <form action="#{e.(action)}" method="post">
        <input type="hidden" name="manifest" value="#{e.(manifest)}">
        <button type="submit">Continue to GitHub</button>
      </form>
      <p><a href="/settings">Cancel</a></p>
    </body>
    </html>
    """
  end
end
