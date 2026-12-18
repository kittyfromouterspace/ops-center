defmodule OpsCenterWeb.Live.AuthHelpers do
  @moduledoc """
  Authorization helpers for LiveView event handlers and mount guards.

  Three user types:
  - :admin — full platform access
  - :user — full platform read access (legacy, same as admin for reads)
  - :mission_user — scoped to projects they have membership in
  """
  import Phoenix.LiveView, only: [put_flash: 3, push_navigate: 2]

  alias OpsCenter.Ash.SafeRead

  require Ash.Query

  @infrastructure_denied_message "INSUFFICIENT CLEARANCE // Mission operators cannot access infrastructure"
  @admin_denied_message "INSUFFICIENT CLEARANCE // Admin access required"
  @project_denied_message "INSUFFICIENT CLEARANCE // You do not have access to this mission"

  @doc """
  Returns true if the user is a platform admin.
  """
  def admin?(user), do: user.platform_role == :admin

  @doc """
  Returns true if the user is a mission user (project-scoped).
  """
  def mission_user?(user), do: user.platform_role == :mission_user

  @doc """
  Returns true if the user has infrastructure access (admin or regular user).
  Mission users do NOT have infrastructure access.
  """
  # B-4847: :user counts as infrastructure staff only when the install says so
  # (USER_ROLE_SCOPE=fleet); otherwise it is scoped like a mission user.
  def has_infrastructure_access?(user), do: OpsCenter.Access.fleet_operator?(user)

  @doc """
  Requires admin role. Returns :ok or {:error, socket}.
  Use in handle_event callbacks.
  """
  def require_admin(socket) do
    if admin?(socket.assigns.current_user) do
      :ok
    else
      {:error, put_flash(socket, :error, @admin_denied_message)}
    end
  end

  @doc """
  Requires infrastructure access (admin or user role). Returns :ok or {:error, socket}.
  Mission users are redirected to /missions.
  Use in LiveView mount/0 for infrastructure pages.
  """
  def require_infrastructure_access(socket) do
    if has_infrastructure_access?(socket.assigns.current_user) do
      :ok
    else
      {:error,
       socket
       |> put_flash(:error, @infrastructure_denied_message)
       |> push_navigate(to: "/missions")}
    end
  end

  @doc """
  Requires that the current user has membership in the given project.
  Admins and regular users always pass.
  Mission users must have a membership record.

  `project_id` — the UUID of the project to check.
  `socket` — must have :current_user and :member_project_ids assigned.

  Returns :ok or {:error, socket}.
  """
  def require_project_access(socket, project_id) do
    user = socket.assigns.current_user

    cond do
      OpsCenter.Access.fleet_operator?(user) ->
        :ok

      project_id in (socket.assigns[:member_project_ids] || []) ->
        :ok

      true ->
        {:error,
         socket
         |> put_flash(:error, @project_denied_message)
         |> push_navigate(to: "/missions")}
    end
  end

  @doc """
  Returns the project membership role for the current user on a given project.
  Returns nil if no membership exists. Admins get :admin pseudo-role.
  """
  def project_role(socket, project_id) do
    user = socket.assigns.current_user

    # B-4847: a platform :user was mapped to project :admin unconditionally,
    # giving every approved user deploy rights on every project.
    if OpsCenter.Access.fleet_operator?(user) do
      :admin
    else
      memberships = socket.assigns[:memberships] || []
      membership = Enum.find(memberships, &(&1.project_id == project_id))
      membership && membership.role
    end
  end

  @doc """
  Checks if the user can perform write actions on a project (deploy, manage members, edit config).
  Admins can always write. Mission users need :owner or :admin membership role.
  """
  def can_manage_project?(socket, project_id) do
    project_role(socket, project_id) in [:admin, :owner]
  end

  @doc """
  Checks if the user can trigger deploys on a project.
  Admins can always deploy. Mission users need :owner, :admin, or :member role.
  """
  def can_deploy_project?(socket, project_id) do
    project_role(socket, project_id) in [:admin, :owner, :member]
  end

  @doc """
  Loads membership data for mission users and assigns it to the socket.
  For admin/user roles, assigns empty lists (they have full access).
  Call this in LiveUserAuth on_mount.
  """
  def load_memberships(socket) do
    user = socket.assigns.current_user

    if OpsCenter.Access.fleet_operator?(user) do
      socket
      |> Phoenix.Component.assign(:memberships, [])
      |> Phoenix.Component.assign(:member_project_ids, [])
    else
      memberships =
        case OpsCenter.Domain.ProjectMembership
             |> Ash.Query.filter(user_id == ^user.id)
             # authz: the actor's own memberships (filtered by user_id)
             |> SafeRead.read(authorize?: false) do
          {:ok, ms} -> ms
          _ -> []
        end

      project_ids = Enum.map(memberships, & &1.project_id)

      socket
      |> Phoenix.Component.assign(:memberships, memberships)
      |> Phoenix.Component.assign(:member_project_ids, project_ids)
    end
  end

  @doc """
  Filters a list of projects to only those the user has access to.
  Admins/users see all projects. Mission users see only their memberships.
  """
  def filter_projects(projects, socket) do
    if has_infrastructure_access?(socket.assigns.current_user) do
      projects
    else
      project_ids = socket.assigns[:member_project_ids] || []
      Enum.filter(projects, &(&1.id in project_ids))
    end
  end

  @doc """
  Filters a list of deployments to only those the user has access to.
  """
  def filter_deployments(deployments, socket) do
    if has_infrastructure_access?(socket.assigns.current_user) do
      deployments
    else
      project_ids = socket.assigns[:member_project_ids] || []
      Enum.filter(deployments, &(&1.project_id in project_ids))
    end
  end
end
