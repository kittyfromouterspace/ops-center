defmodule OpsCenterWeb.LiveUserAuth do
  @moduledoc """
  Helpers for authenticating users in LiveViews.
  """

  use OpsCenterWeb, :verified_routes

  import Phoenix.Component

  alias OpsCenter.MissionControl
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

  # Loads the project list for the sidebar. Mission users see only the
  # projects they're members of; admins/users see all. Sorted by name.
  defp assign_sidebar_projects(socket) do
    user = socket.assigns[:current_user]

    project_summaries = if user, do: MissionControl.dashboard(user).project_summaries, else: []

    sidebar_projects =
      if user do
        project_summaries
        |> Enum.map(& &1.project)
        |> AuthHelpers.filter_projects(socket)
        |> Enum.sort_by(&String.downcase(&1.name || ""))
      else
        []
      end

    sidebar_project_statuses = Map.new(project_summaries, &{&1.project.id, &1.pill})

    # B-5057: the Approvals entry's badge (admins only; proposals only, the
    # add-on's cards would cost an HTTP call on every page).
    approvals_count =
      if user && user.platform_role == :admin,
        do: OpsCenter.Approvals.pending_count(user),
        else: 0

    socket
    |> Phoenix.Component.assign(:sidebar_projects, sidebar_projects)
    |> Phoenix.Component.assign(:sidebar_project_statuses, sidebar_project_statuses)
    |> Phoenix.Component.assign(:sidebar_approvals_count, approvals_count)
    # B-5059: a section per healthy add-on with a UI (cache only, no HTTP).
    |> Phoenix.Component.assign(:sidebar_addons, OpsCenter.Addons.nav_for(user))
  end
end
