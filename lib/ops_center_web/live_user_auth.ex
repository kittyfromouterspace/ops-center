defmodule OpsCenterWeb.LiveUserAuth do
  @moduledoc """
  Helpers for authenticating users in LiveViews.
  """

  use OpsCenterWeb, :verified_routes

  import Phoenix.Component

  alias OpsCenter.Accounts.AccessRevocation
  alias OpsCenterWeb.Live.AuthHelpers

  def on_mount(:current_user, _params, session, socket) do
    {:cont, AshAuthentication.Phoenix.LiveSession.assign_new_resources(socket, session)}
  end

  def on_mount(:live_user_optional, _params, _session, socket) do
    if socket.assigns[:current_user] do
      {:cont, socket}
    else
      {:cont, assign(socket, :current_user, nil)}
    end
  end

  def on_mount(:assign_nav_path, _params, _session, socket) do
    socket = assign_sidebar_projects(socket)

    {:cont,
     Phoenix.LiveView.attach_hook(socket, :nav_path, :handle_params, fn _params, uri, socket ->
       path = URI.parse(uri).path
       {:cont, assign(socket, :current_path, path)}
     end)}
  end

  def on_mount(:live_user_required, _params, session, socket) do
    if socket.assigns[:current_user] do
      user = socket.assigns.current_user

      if user.status == :active do
        if user.totp_enabled && !totp_verified?(session) do
          {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/totp-verify")}
        else
          # Load membership data for mission users (used for access control)
          socket = AuthHelpers.load_memberships(socket)
          {:cont, close_when_access_ends(socket, user)}
        end
      else
        {:halt,
         socket
         |> Phoenix.LiveView.put_flash(:error, "Account not active. Contact an administrator.")
         |> Phoenix.LiveView.redirect(to: ~p"/sign-in")}
      end
    else
      {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/sign-in")}
    end
  end

  # Admin-only LiveViews. Must run AFTER :live_user_required in the on_mount
  # stack so current_user (and its status/TOTP gate) is already resolved. The
  # (The /agent surface this referred to was removed with B-1169; the
  # proposal-approval path is now the MCP tools of B-1570.)
  # /agent surface is admin-only: it exposes full infrastructure state to the
  # operator's agent and the (admin-gated, approval-gated) action proposals.
  def on_mount(:live_admin_required, _params, _session, socket) do
    case socket.assigns[:current_user] do
      %{platform_role: :admin} ->
        {:cont, socket}

      _ ->
        {:halt,
         socket
         |> Phoenix.LiveView.put_flash(:error, "Admin access required.")
         |> Phoenix.LiveView.redirect(to: ~p"/")}
    end
  end

  # B-5398: a page that is not in the user's sidebar refuses them, with the
  # same predicate (OpsCenterWeb.Can) the sidebar uses. Declared in the
  # LiveView itself: `on_mount {OpsCenterWeb.LiveUserAuth, {:require, :staff}}`.
  def on_mount({:require, ability}, _params, _session, socket) do
    if OpsCenterWeb.Can.can?(socket.assigns[:current_user], ability) do
      {:cont, socket}
    else
      {:halt,
       socket
       |> Phoenix.LiveView.put_flash(:error, "You do not have access to that page.")
       |> Phoenix.LiveView.redirect(to: ~p"/missions")}
    end
  end

  def on_mount(:live_no_user, _params, _session, socket) do
    if socket.assigns[:current_user] do
      {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/")}
    else
      {:cont, assign(socket, :current_user, nil)}
    end
  end

  # B-5399: a page that is open when the account is deactivated or rejected
  # goes to the sign-in page at once, not at the next navigation.
  defp close_when_access_ends(socket, user) do
    if Phoenix.LiveView.connected?(socket), do: AccessRevocation.subscribe(user.id)

    socket
    |> Phoenix.LiveView.detach_hook(:access_revoked, :handle_info)
    |> Phoenix.LiveView.attach_hook(:access_revoked, :handle_info, fn
      {:user_access_revoked, id}, socket when id == user.id ->
        {:halt,
         socket
         |> Phoenix.LiveView.put_flash(:error, "Account not active. Contact an administrator.")
         |> Phoenix.LiveView.redirect(to: ~p"/sign-in")}

      _message, socket ->
        {:cont, socket}
    end)
  end

  defp totp_verified?(session) do
    Map.get(session, "totp_verified", false)
  end

  # Loads the sidebar's data (B-5063: OpsCenterWeb.Nav builds it, the layout
  # renders it, GET /nav serves it as JSON). Mission users see only the
  # projects they're members of; admins/users see all. Sorted by name.
  defp assign_sidebar_projects(socket) do
    user = socket.assigns[:current_user]
    nav = OpsCenterWeb.Nav.load(user, socket: socket)

    socket
    |> Phoenix.Component.assign(:sidebar_projects, nav.projects)
    |> Phoenix.Component.assign(:sidebar_project_statuses, nav.statuses)
    |> Phoenix.Component.assign(:sidebar_approvals_count, nav.approvals_count)
    |> Phoenix.Component.assign(:sidebar_incidents_count, nav.incidents_count)
    |> Phoenix.Component.assign(:sidebar_inbox_count, nav.inbox_count)
    |> Phoenix.Component.assign(:sidebar_addons, nav.addons)
  end
end
