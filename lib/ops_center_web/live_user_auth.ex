defmodule OpsCenterWeb.LiveUserAuth do
  @moduledoc """
  Helpers for authenticating users in LiveViews.
  """

  use OpsCenterWeb, :verified_routes

  import Phoenix.Component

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
          {:cont, socket}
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

  def on_mount(:live_user_required_no_totp_check, _params, _session, socket) do
    if socket.assigns[:current_user] do
      {:cont, socket}
    else
      {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/sign-in")}
    end
  end

  def on_mount(:live_no_user, _params, _session, socket) do
    if socket.assigns[:current_user] do
      {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/")}
    else
      {:cont, assign(socket, :current_user, nil)}
    end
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
    |> Phoenix.Component.assign(:sidebar_addons, nav.addons)
  end
end
