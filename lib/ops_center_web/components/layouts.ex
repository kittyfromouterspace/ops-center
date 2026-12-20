defmodule OpsCenterWeb.Layouts do
  @moduledoc """
  Layouts for the Ops Center application.
  """
  use OpsCenterWeb, :html

  embed_templates "layouts/*"

  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current scope"

  attr :current_user, :map, default: nil, doc: "the current user"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <.app_shell id="ops-shell" main_id="ops-main" mobile_title="OPS//CENTER">
      <:mobile_actions>
        <span class="cyber-status-dot online mr-2"></span>
        <span class="text-xs text-primary/60">ONLINE</span>
      </:mobile_actions>

      <:sidebar_header>
        <.app_header
          title="OPS//CENTER"
          subtitle="Cyber Command v2.0"
          image_src={~p"/images/ops-center-mark.svg"}
        />

        <%!-- System Status Bar --%>
        <div class="px-4 py-2 border-b border-primary/10 flex items-center justify-between">
          <div class="flex items-center gap-1.5">
            <span class="cyber-status-dot online"></span>
            <span class="text-[0.6rem] tracking-wider text-success/80 uppercase">
              Systems Nominal
            </span>
          </div>
          <span class="text-[0.55rem] text-primary/30 tracking-wider font-mono">
            {if mission_user?(assigns), do: "SEC-LVL:2", else: "SEC-LVL:5"}
          </span>
        </div>
      </:sidebar_header>

      <:sidebar_nav>
        <ul class="menu flex-1 p-2 overflow-y-auto">
          <%!-- God-view entries (admin/user only) --%>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/" class={nav_active(assigns, :dashboard)}>
              <.icon name="hero-command-line" class="size-4" />
              <span>Mission Control</span>
            </.link>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/atlas" class={nav_active(assigns, :atlas)}>
              <.icon name="hero-globe-alt" class="size-4" />
              <span>Infrastructure Atlas</span>
            </.link>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/drift" class={nav_active(assigns, :drift)}>
              <.icon name="hero-arrows-right-left" class="size-4" /> Drift
            </.link>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/cost-allocation" class={nav_active(assigns, :cost_allocation)}>
              <.icon name="hero-banknotes" class="size-4" /> Cost
            </.link>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/backlog" class={nav_active(assigns, :backlog)}>
              <.icon name="hero-queue-list" class="size-4" /> Backlog
            </.link>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/documents" class={nav_active(assigns, :documents)}>
              <.icon name="hero-document-text" class="size-4" /> Documents
            </.link>
          </li>

          <%!-- Missions: enumerate projects the user has access to --%>
          <li class="menu-title mt-4">
            <span class="flex items-center gap-1">
              <span class="w-2 h-px bg-secondary/50"></span>
              Missions <span class="flex-1 h-px bg-secondary/20"></span>
            </span>
          </li>
          <li :for={project <- assigns[:sidebar_projects] || []}>
            <.link
              navigate={"/missions/#{project.slug}"}
              class={nav_active_project(assigns, project)}
            >
              <span
                class={[
                  "cyber-status-dot",
                  project_dot_class(assigns, project)
                ]}
                role="img"
                aria-label={project_status_label(assigns, project)}
                title={project_status_label(assigns, project)}
              ></span>
              <span class="truncate">{project.name}</span>
            </.link>
          </li>
          <li :if={(assigns[:sidebar_projects] || []) == []} class="menu-disabled">
            <span class="text-xs text-base-content/40 italic">
              No missions assigned
            </span>
          </li>

          <%!-- Admin: cross-cutting infrastructure --%>
          <li :if={!mission_user?(assigns)} class="menu-title mt-4">
            <span class="flex items-center gap-1">
              <span class="w-2 h-px bg-secondary/50"></span>
              Infrastructure <span class="flex-1 h-px bg-secondary/20"></span>
            </span>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/servers" class={nav_active(assigns, :servers)}>
              <.icon name="hero-server" class="size-4" /> Nodes
            </.link>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/databases" class={nav_active(assigns, :databases)}>
              <.icon name="hero-circle-stack" class="size-4" /> Datastores
            </.link>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/logs" class={nav_active(assigns, :logs)}>
              <.icon name="hero-signal" class="size-4" /> Signal Intel
            </.link>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/backups" class={nav_active(assigns, :backups)}>
              <.icon name="hero-archive-box" class="size-4" /> Data Vaults
            </.link>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/secrets" class={nav_active(assigns, :secrets)}>
              <.icon name="hero-key" class="size-4" /> Crypto Keys
            </.link>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/host-security" class={nav_active(assigns, :host_security)}>
              <.icon name="hero-bug-ant" class="size-4" /> Threat Detection
            </.link>
          </li>

          <%!-- B-5059: one section per healthy add-on with a UI ("Agents").
               Its pages are another application under ops center's edge,
               so these are plain links (full page loads). --%>
          <li :for={addon <- assigns[:sidebar_addons] || []} id={"nav-addon-#{addon.slug}"}>
            <h2 class="menu-title mt-4">
              <span class="flex items-center gap-1">
                <span class="w-2 h-px bg-secondary/50"></span>
                {addon.name} <span class="flex-1 h-px bg-secondary/20"></span>
              </span>
            </h2>
            <ul>
              <li :for={item <- addon.items}>
                <a href={item.href}>
                  <.icon name={item.icon || "hero-puzzle-piece"} class="size-4" /> {item.label}
                </a>
              </li>
            </ul>
          </li>

          <%!-- Admin tools --%>
          <li :if={!mission_user?(assigns)} class="menu-title mt-4">
            <span class="flex items-center gap-1">
              <span class="w-2 h-px bg-secondary/50"></span>
              Admin <span class="flex-1 h-px bg-secondary/20"></span>
            </span>
          </li>
          <li :if={admin?(assigns)}>
            <.link navigate="/approvals" class={nav_active(assigns, :approvals)}>
              <.icon name="hero-hand-raised" class="size-4" /> Approvals
              <span
                :if={(assigns[:sidebar_approvals_count] || 0) > 0}
                id="nav-approvals-count"
                class="badge badge-xs badge-warning"
              >
                {assigns[:sidebar_approvals_count]}
              </span>
            </.link>
          </li>
          <li :if={admin?(assigns)}>
            <.link navigate="/dispatch-audit" class={nav_active(assigns, :dispatch_audit)}>
              <.icon name="hero-shield-check" class="size-4" /> Dispatch Audit
            </.link>
          </li>
          <li :if={admin?(assigns)}>
            <.link navigate="/reboot-waves" class={nav_active(assigns, :reboot_waves)}>
              <.icon name="hero-arrow-path" class="size-4" /> Reboot Waves
            </.link>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/users" class={nav_active(assigns, :users)}>
              <.icon name="hero-user-group" class="size-4" /> Operators
            </.link>
          </li>
          <li :if={!mission_user?(assigns)}>
            <.link navigate="/settings" class={nav_active(assigns, :settings)}>
              <.icon name="hero-adjustments-horizontal" class="size-4" /> Sys Config
            </.link>
          </li>

          <%!-- Personal --%>
          <li class="menu-title mt-4">
            <span class="flex items-center gap-1">
              <span class="w-2 h-px bg-secondary/50"></span>
              Personal <span class="flex-1 h-px bg-secondary/20"></span>
            </span>
          </li>
          <li>
            <.link navigate="/notifications" class={nav_active(assigns, :notifications)}>
              <.icon name="hero-bell" class="size-4" /> Notifications
            </.link>
          </li>
          <li>
            <.link navigate="/security" class={nav_active(assigns, :security)}>
              <.icon name="hero-shield-check" class="size-4" /> Security
            </.link>
          </li>
        </ul>
      </:sidebar_nav>

      <:sidebar_footer>
        <div class="p-3 border-t border-primary/15 space-y-2">
          <.theme_toggle />
          <div :if={assigns[:current_user] && @current_user} class="flex items-center gap-2">
            <div class="w-6 h-6 rounded-sm border border-primary/30 flex items-center justify-center">
              <.icon name="hero-user" class="size-3.5 text-primary/70" />
            </div>
            <div class="flex-1 min-w-0">
              <div class="text-[0.65rem] tracking-wider text-primary/50 uppercase">Operator</div>
              <div class="text-xs truncate text-primary/80">{@current_user.email}</div>
            </div>
          </div>
          <div class="flex items-center justify-between">
            <span class="system-ticker">
              <span class="animate-cyber-pulse">SYS::ACTIVE</span>
            </span>
            <.link
              :if={assigns[:current_user] && @current_user}
              href="/sign-out"
              class="btn btn-ghost btn-xs text-error/70 hover:text-error"
            >
              Disconnect
            </.link>
          </div>
        </div>
      </:sidebar_footer>

      {if assigns[:inner_content], do: @inner_content, else: render_slot(@inner_block)}
    </.app_shell>

    <.flash_group flash={@flash} />
    """
  end

  defp mission_user?(assigns) do
    assigns[:current_user] != nil and assigns.current_user.platform_role == :mission_user
  end

  defp admin?(assigns) do
    assigns[:current_user] != nil and assigns.current_user.platform_role == :admin
  end

  @nav_paths %{
    dashboard: "/",
    atlas: "/atlas",
    drift: "/drift",
    cost_allocation: "/cost-allocation",
    backlog: "/backlog",
    documents: "/documents",
    servers: "/servers",
    vms: "/vms",
    databases: "/databases",
    projects: "/projects",
    deployments: "/deployments",
    build: "/build",
    logs: "/logs",
    backups: "/backups",
    secrets: "/secrets",
    host_security: "/host-security",
    users: "/users",
    approvals: "/approvals",
    dispatch_audit: "/dispatch-audit",
    reboot_waves: "/reboot-waves",
    security: "/security",
    notifications: "/notifications",
    settings: "/settings"
  }

  defp nav_active(assigns, page) do
    current_path = assigns[:current_path] || ""
    prefix = Map.get(@nav_paths, page, "")

    match? =
      case page do
        :dashboard -> current_path == "/"
        _ -> current_path == prefix or String.starts_with?(current_path, prefix <> "/")
      end

    if match?, do: "active", else: ""
  end

  defp nav_active_project(assigns, project) do
    current_path = assigns[:current_path] || ""

    match? =
      String.starts_with?(current_path, "/projects/#{project.id}") or
        String.starts_with?(current_path, "/missions/#{project.slug}")

    if match?, do: "active", else: ""
  end

  defp project_dot_class(assigns, project) do
    case project_mission_status(assigns, project) do
      :ok -> "online"
      :down -> "critical"
      :drift -> "warning"
      :warn -> "warning"
      :paused -> "warning"
      :no_intent -> "warning"
      :no_replicas -> "warning"
      _ -> ""
    end
  end

  defp project_status_label(assigns, project) do
    case project_mission_status(assigns, project) do
      :ok -> "Mission status: ok"
      :down -> "Mission status: down"
      :drift -> "Mission status: drift"
      :warn -> "Mission status: warning"
      :paused -> "Mission status: paused"
      :no_intent -> "Mission status: no intent"
      :no_replicas -> "Mission status: no replicas"
      # (the `|| "unknown"` fallback was unreachable: the status here is proven
      # non-nil by Elixir 1.20's type system)
      status -> "Mission status: #{status}"
    end
  end

  defp project_mission_status(assigns, project) do
    Map.get(assigns[:sidebar_project_statuses] || %{}, project.id) ||
      project_status_to_pill(project.status)
  end

  defp project_status_to_pill(:running), do: :ok
  defp project_status_to_pill(:deploying), do: :warn
  defp project_status_to_pill(:error), do: :down
  defp project_status_to_pill(_), do: :unknown
end
