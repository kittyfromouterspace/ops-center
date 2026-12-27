defmodule OpsCenterWeb.Layouts do
  @moduledoc """
  Layouts for the Ops Center application.
  """
  use OpsCenterWeb, :html

  embed_templates "layouts/*"

  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :heading, :string, required: true, doc: "the page's one heading, also its tab title"

  slot :lead, required: true, doc: "one sentence: what the page is for and what happens next"
  slot :inner_block, required: true
  slot :footer, doc: "the ways out of the page, one link each"

  @doc """
  The layout of every page before the app (B-5407): the logo and the name
  above one card with the heading, one sentence, the flash messages and the
  form. It uses the theme's own colours, so light and dark both work.
  """
  def auth(assigns) do
    ~H"""
    <main class="min-h-screen flex items-center justify-center p-4">
      <div class="w-full max-w-md">
        <div id="auth-brand" class="flex items-center justify-center gap-3 mb-6">
          <img src={~p"/images/ops-center-mark.svg"} alt="" width="40" height="40" class="size-10" />
          <span class="text-2xl font-bold tracking-wider text-primary">OpsCenter</span>
        </div>

        <div id="auth-card" class="cyber-card p-8">
          <div class="text-center mb-6">
            <h1 class="text-lg font-bold tracking-wider text-primary">{@heading}</h1>
            <p id="auth-lead" class="text-sm text-base-content/70 mt-2">{render_slot(@lead)}</p>
          </div>

          <div class="hud-divider mb-6"></div>

          <p
            :if={message = Phoenix.Flash.get(@flash, :error)}
            id="auth-flash-error"
            role="alert"
            class="text-sm text-error text-center mb-4"
          >
            {message}
          </p>
          <p
            :if={message = Phoenix.Flash.get(@flash, :info)}
            id="auth-flash-info"
            role="status"
            class="text-sm text-success text-center mb-4"
          >
            {message}
          </p>

          {render_slot(@inner_block)}

          <div :if={@footer != []} class="mt-6">
            <div class="hud-divider mb-4"></div>
            <ul class="space-y-2 text-center text-sm text-base-content/70">
              <li :for={link <- @footer}>{render_slot(link)}</li>
            </ul>
          </div>
        </div>
      </div>
    </main>
    """
  end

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
        <%!-- B-5063: the sidebar is data (OpsCenterWeb.Nav); GET /nav serves
             the same sections as JSON to add-on pages under this origin. --%>
        <ul class="menu flex-1 p-2 overflow-y-auto">
          <%= for section <- nav_sections(assigns) do %>
            <%= cond do %>
              <% section[:addon] -> %>
                <%!-- B-5059: an add-on's pages are another application under
                     ops center's edge, so these are plain links. --%>
                <li id={"nav-addon-#{section.addon}"}>
                  <h2 class="menu-title mt-4">
                    <span class="flex items-center gap-1">
                      <span class="w-2 h-px bg-secondary/50"></span>
                      {section.title} <span class="flex-1 h-px bg-secondary/20"></span>
                    </span>
                  </h2>
                  <ul>
                    <li :for={item <- section.items}>
                      <a href={item.href}>
                        <.icon name={item.icon} class="size-4" /> {item.label}
                      </a>
                    </li>
                  </ul>
                </li>
              <% true -> %>
                <li :if={section.title} class="menu-title mt-4">
                  <span class="flex items-center gap-1">
                    <span class="w-2 h-px bg-secondary/50"></span>
                    <.link :if={section[:href]} navigate={section.href} class="hover:text-primary">
                      {section.title}
                    </.link>
                    <span :if={!section[:href]}>{section.title}</span>
                    <span class="flex-1 h-px bg-secondary/20"></span>
                  </span>
                </li>
                <li :for={item <- section.items}>
                  <.link
                    :if={section.id == :missions}
                    navigate={item.href}
                    class={nav_active_project(assigns, item.project)}
                  >
                    <span
                      class={["cyber-status-dot", project_dot_class(assigns, item.project)]}
                      role="img"
                      aria-label={project_status_label(assigns, item.project)}
                      title={project_status_label(assigns, item.project)}
                    ></span>
                    <span class="truncate">{item.label}</span>
                  </.link>
                  <.link
                    :if={section.id != :missions}
                    navigate={item.href}
                    class={nav_active(assigns, item.href)}
                  >
                    <.icon name={item.icon} class="size-4" /> {item.label}
                    <span
                      :if={(item[:badge] || 0) > 0}
                      id={"nav-#{item.id}-count"}
                      class="badge badge-xs badge-warning"
                    >
                      {item.badge}
                    </span>
                  </.link>
                </li>
                <li
                  :if={section.id == :missions and section.items == []}
                  class="menu-disabled"
                >
                  <span class="text-xs text-base-content/40 italic">
                    No missions assigned
                  </span>
                </li>
            <% end %>
          <% end %>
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
          <div
            :if={assigns[:current_user] && @current_user}
            data-running-version
            title={running_version_title()}
            class="text-[0.65rem] tracking-wider text-primary/40 truncate"
          >
            {running_version_label()}
          </div>
          <div class="flex items-center justify-between">
            <span class="system-ticker">
              <span class="animate-cyber-pulse">SYS::ACTIVE</span>
            </span>
            <%!-- B-5407: a form that posts, so signing out does not depend on
                 JavaScript and never lands on the confirmation page. --%>
            <.form
              :if={assigns[:current_user] && @current_user}
              for={%{}}
              id="sidebar-sign-out"
              action={~p"/sign-out"}
              method="delete"
            >
              <.button type="submit" variant="ghost" size="xs">Sign out</.button>
            </.form>
          </div>
        </div>
      </:sidebar_footer>

      {if assigns[:inner_content], do: @inner_content, else: render_slot(@inner_block)}
    </.app_shell>

    <.flash_group flash={@flash} />
    <%!-- B-5393: a guarded action asks for a fresh TOTP code on the page. --%>
    <OpsCenterWeb.StepUpPrompt.prompt :if={assigns[:step_up]} state={assigns[:step_up]} />
    """
  end

  # B-5229: the release this VM runs (cached in RunningVersion).
  defp running_version_label, do: OpsCenter.RunningVersion.label(OpsCenter.RunningVersion.current())

  defp running_version_title do
    case OpsCenter.RunningVersion.current() do
      %{artifact: a} when is_binary(a) -> "artifact #{a}"
      _ -> "no artifact (development build)"
    end
  end

  defp nav_sections(assigns) do
    OpsCenterWeb.Nav.sections(assigns[:current_user], %{
      projects: assigns[:sidebar_projects] || [],
      statuses: assigns[:sidebar_project_statuses] || %{},
      approvals_count: assigns[:sidebar_approvals_count] || 0,
      incidents_count: assigns[:sidebar_incidents_count] || 0,
      addons: assigns[:sidebar_addons] || []
    })
  end

  defp mission_user?(assigns) do
    assigns[:current_user] != nil and assigns.current_user.platform_role == :mission_user
  end

  # B-5397: an entry is active on its own path and below it, so a detail
  # page (/servers/:id, /vms/:id) highlights its list entry. VM and finding
  # details belong to the Servers and Logs entries; Mission Control only on /.
  @detail_owner [{"/vms", "/servers"}, {"/log-analysis", "/logs"}, {"/alerts", "/"}]

  defp nav_active(assigns, href) do
    path = assigns[:current_path] || ""

    owner =
      Enum.find_value(@detail_owner, path, fn {prefix, owner} ->
        if path == prefix or String.starts_with?(path, prefix <> "/"), do: owner
      end)

    match? =
      case href do
        "/" -> owner == "/"
        _ -> owner == href or String.starts_with?(owner, href <> "/")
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
      :updating -> "warning"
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
      :updating -> "Mission status: updating"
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
