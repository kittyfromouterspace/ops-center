defmodule OpsCenterWeb.SettingsLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Accounts.AuthEvent
  alias OpsCenter.Addons
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.GitHubApp
  alias OpsCenter.Infrastructure.GitHubClient
  alias OpsCenter.Infrastructure.GitHubProvisioner
  alias OpsCenter.Infrastructure.GitHubToken

  require Ash.Query

  @login_event_types ["login_success", "login_success_magic_link"]

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns.current_user
    {fleet_api_keys, last_login_by_user} = load_fleet_api_key_data(current_user)

    if current_user.platform_role == :admin do
      {:ok,
       socket
       |> assign(
         page_title: OpsCenterWeb.Nav.title(:settings),
         active_tab: :general,
         github_connected: GitHubProvisioner.github_connected?(),
         # B-5293: checked against GitHub (cached); only once connected
         github_status: if(connected?(socket), do: GitHubToken.status()),
         github_app: GitHubApp.info(),
         # B-54: read from GitHub when the GITHUB tab opens
         github_app_permissions: nil,
         github_username: GitHubProvisioner.github_username(),
         github_configured: github_oauth_configured?(),
         llm_save_flash: nil,
         system_api_key_status: load_system_api_key_status(current_user),
         fleet_api_keys: fleet_api_keys,
         last_login_by_user: last_login_by_user,
         default_webhook_kind: default_webhook_kind()
       )
       |> assign_addons()}
    else
      {:ok,
       socket
       |> put_flash(:error, "INSUFFICIENT CLEARANCE // Admin access required")
       |> push_navigate(to: "/")}
    end
  end

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) do
    socket = assign(socket, active_tab: String.to_existing_atom(tab))

    {:noreply, if(socket.assigns.active_tab == :github, do: assign_app_permissions(socket), else: socket)}
  end

  def handle_event("revoke_fleet_key", %{"id" => id}, socket) do
    actor = socket.assigns.current_user

    with true <- actor.platform_role == :admin,
         {:ok, key} <- Ash.get(ApiKey, id, actor: actor),
         {:ok, _revoked} <-
           key
           |> Ash.Changeset.for_update(:revoke, %{}, actor: actor)
           |> Ash.update() do
      {fleet_api_keys, last_login_by_user} = load_fleet_api_key_data(actor)

      {:noreply,
       socket
       |> put_flash(:info, "API key revoked")
       |> assign(
         system_api_key_status: load_system_api_key_status(actor),
         fleet_api_keys: fleet_api_keys,
         last_login_by_user: last_login_by_user
       )}
    else
      _ -> {:noreply, put_flash(socket, :error, "Failed to revoke API key")}
    end
  end

  def handle_event("disconnect_github", _params, socket) do
    # Delete GitHub secrets
    for key <- ~w(access_token username) do
      # --- B-5059: add-on registry ---------------------------------------------------
      case Secret.get_by_service_and_key("github", key,
             actor: socket.assigns.current_user,
             not_found_error?: false
           ) do
        {:ok, secret} when not is_nil(secret) ->
          Ash.destroy(secret, actor: socket.assigns.current_user)

        _ ->
          :ok
      end
    end

    GitHubToken.reset_cache()

    {:noreply,
     socket
     |> assign(
       github_connected: GitHubProvisioner.github_connected?(),
       github_username: nil,
       github_status: GitHubToken.status()
     )
     |> put_flash(:info, "GitHub disconnected")}
  end

  # B-5294: an org owner who is not signed in to OpsCenter may have installed
  # the app; GitHub's list of this app's installations is the authority.
  def handle_event("check_github_installation", _params, socket) do
    socket =
      case GitHubApp.adopt_installation(nil) do
        {:ok, %{account: account}} ->
          put_flash(socket, :info, "GitHub App installed on #{account}")

        {:error, reason} ->
          put_flash(socket, :error, "No installation adopted: #{inspect(reason)}")
      end

    {:noreply, refresh_github(socket)}
  end

  def handle_event("remove_github_app", _params, socket) do
    :ok = GitHubApp.remove()

    {:noreply,
     socket
     |> refresh_github()
     |> put_flash(:info, "GitHub App credentials removed. Delete the app on GitHub too.")}
  end

  def handle_event("save_addon", %{"addon" => params}, socket) do
    case Addons.create(params, socket.assigns.current_user) do
      {:ok, addon} ->
        Addons.refresh(addon.slug)

        {:noreply,
         socket
         |> put_flash(:info, "Add-on #{addon.slug} registered.")
         |> assign_addons()}

      {:error, msg} ->
        {:noreply,
         socket
         |> put_flash(:error, "Could not register the add-on: #{msg}")
         |> assign(addon_form: to_form(Map.delete(params, "token"), as: :addon))}
    end
  end

  def handle_event("check_addon", %{"slug" => slug}, socket) do
    Addons.refresh(slug)
    {:noreply, assign_addons(socket)}
  end

  def handle_event("toggle_addon", %{"id" => id, "enabled" => enabled}, socket) do
    case Addons.set_enabled(id, enabled == "true", socket.assigns.current_user) do
      {:ok, addon} ->
        Addons.refresh(addon.slug)
        {:noreply, assign_addons(socket)}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_event("delete_addon", %{"id" => id}, socket) do
    case Addons.delete(id, socket.assigns.current_user) do
      :ok -> {:noreply, socket |> put_flash(:info, "Add-on removed.") |> assign_addons()}
      {:error, msg} -> {:noreply, put_flash(socket, :error, msg)}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:settings)}
      subtitle="Settings for this OpsCenter installation."
    />

    <.tab_nav
      tabs={[
        {"GENERAL", :general},
        {"GITHUB", :github},
        {"ANSIBLE", :ansible},
        {"NOTIFICATIONS", :notifications},
        {"API KEY STATUS", :api_keys},
        {"ADD-ONS", :addons}
      ]}
      active_tab={@active_tab}
    />

    <div :if={@active_tab == :general}>
      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <.dossier_card title="Display" subtitle="interface parameters">
          <:field label="Refresh Interval">5 seconds</:field>
          <:field label="Theme">Cyberdeck</:field>
        </.dossier_card>
      </div>
    </div>

    <div :if={@active_tab == :github}>
      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <.dossier_card title="GitHub Integration" subtitle="OAuth + deploy automation">
          <:field label="Status">
            <span :if={@github_connected && app_mode?(@github_status)} class="text-success">
              Connected via GitHub App
            </span>
            <span :if={@github_connected && !app_mode?(@github_status)} class="text-success">
              Connected as {@github_username || "unknown"}
            </span>
            <span :if={!@github_connected} class="text-warning">Not connected</span>
            <p :if={@github_connected && rejected?(@github_status)} class="text-error text-xs mt-1">
              GitHub refuses the token: reconnect GitHub.
            </p>
          </:field>
          <:field :if={@github_connected} label="Capabilities">
            Deploy key creation, webhook management
          </:field>
        </.dossier_card>

        <div class="cyber-card">
          <div class="px-4 py-2 border-b border-primary/10 bg-primary/[0.03]">
            <span class="text-[0.55rem] text-primary/20 tracking-widest">DOSSIER</span>
          </div>
          <div class="px-4 pt-3 pb-2">
            <h3 class="text-sm font-bold tracking-wider text-primary">Actions</h3>
            <p class="text-[0.6rem] tracking-wider text-base-content/40 uppercase mt-0.5">
              manage connection
            </p>
          </div>
          <div class="hud-divider mx-4"></div>
          <div class="px-4 py-4 space-y-3">
            <div :if={!@github_connected && @github_configured && is_admin?(@current_user)}>
              <%!-- B-1458 (SEC-06): the flow starts at a controller that seeds a
                   one-time state into the session — the URL is no longer
                   pre-built here with a throwaway state. --%>
              <a href="/auth/github/start" class="btn btn-primary btn-sm">
                Connect GitHub Account
              </a>
              <p class="text-xs text-base-content/60 mt-1">
                Authorizes OpsCenter to create deploy keys and webhooks on your repos.
                Requires "repo" scope.
              </p>
            </div>

            <div :if={!@github_configured}>
              <p class="text-warning text-sm">
                GitHub OAuth not configured. Set GITHUB_CLIENT_ID and GITHUB_CLIENT_SECRET
                environment variables.
              </p>
            </div>

            <div :if={@github_connected}>
              <button
                phx-click="disconnect_github"
                data-confirm="Disconnect GitHub? Existing deploy keys and webhooks will remain on repos."
                class="btn btn-outline btn-error btn-sm"
              >
                Disconnect GitHub
              </button>
            </div>
          </div>
        </div>
      </div>

      <%!-- B-5294: OpsCenter's own GitHub App (installation tokens) --%>
      <div class="mt-4">
        <.dossier_card title="GitHub App" subtitle="org-owned access, no personal token">
          <:field :if={@github_app} label="App">
            {@github_app.slug}<span :if={@github_app.owner}> (owner {@github_app.owner})</span>
          </:field>
          <:field :if={@github_app} label="Installation">
            <span :if={@github_app.installed?} class="text-success">
              Installed on {@github_app.account}
            </span>
            <span :if={!@github_app.installed?} class="text-warning">not installed yet</span>
          </:field>
          <:field :if={@github_app_permissions} label="Permissions">
            <% p = permission_view(@github_app_permissions) %>
            <span class={p.class}>{p.text}</span>
            <a :if={p.url} href={p.url} target="_blank" rel="noopener" class="link link-primary ml-1">
              {p.link}
            </a>
          </:field>
          <:field :if={!@github_app} label="Status">No GitHub App yet</:field>
        </.dossier_card>
        <div :if={is_admin?(@current_user)} class="px-1 py-3 space-y-2">
          <form
            :if={!@github_app}
            action="/auth/github/app/new"
            method="get"
            class="flex flex-wrap gap-2 items-end"
          >
            <label class="text-xs">
              Organisation login (empty: your account)
              <input type="text" name="org" class="input input-bordered input-sm block" />
            </label>
            <label class="text-xs">
              App name (unique on GitHub)
              <input
                type="text"
                name="name"
                maxlength="34"
                class="input input-bordered input-sm block"
              />
            </label>
            <button type="submit" class="btn btn-primary btn-sm">Create GitHub App</button>
          </form>
          <div :if={@github_app} class="flex gap-2">
            <a
              :if={!@github_app.installed?}
              href={"https://github.com/apps/#{@github_app.slug}/installations/new"}
              class="btn btn-primary btn-sm"
            >
              Install on GitHub
            </a>
            <button phx-click="check_github_installation" class="btn btn-outline btn-sm">
              Check installation
            </button>
            <button
              phx-click="remove_github_app"
              data-confirm="Remove the GitHub App's credentials from OpsCenter? Delete the app on GitHub afterwards."
              class="btn btn-outline btn-error btn-sm"
            >
              Remove GitHub App credentials
            </button>
          </div>
        </div>
      </div>

      <div :if={@github_connected} class="mt-4">
        <div class="cyber-card">
          <div class="px-4 py-2 border-b border-primary/10 bg-primary/[0.03]">
            <span class="text-[0.55rem] text-primary/20 tracking-widest">DOSSIER</span>
          </div>
          <div class="px-4 pt-3 pb-2">
            <h3 class="text-sm font-bold tracking-wider text-primary">How It Works</h3>
            <p class="text-[0.6rem] tracking-wider text-base-content/40 uppercase mt-0.5">
              automated setup
            </p>
          </div>
          <div class="hud-divider mx-4"></div>
          <div class="px-4 py-4 text-sm space-y-2">
            <p>When you provision a new project, OpsCenter will automatically:</p>
            <ol class="list-decimal list-inside space-y-1 text-base-content/80">
              <li>Generate an Ed25519 SSH keypair for the project</li>
              <li>Add the public key as a read-only deploy key on the GitHub repo</li>
              <li>Create a push webhook pointing at OpsCenter's webhook endpoint</li>
              <li>Install the private key on the build VM for git clone access</li>
              <li>Store all secrets encrypted in the secret engine</li>
            </ol>
            <p class="text-base-content/60 mt-2">
              Pushes to the project's target branch will automatically trigger deployments.
            </p>
          </div>
        </div>
      </div>
    </div>

    <div :if={@active_tab == :ansible}>
      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <.dossier_card title="Ansible" subtitle="automation engine">
          <:field label="Infra Path">
            {ansible_config(:infrastructure_path, "/home/ops/infrastructure")}
          </:field>
        </.dossier_card>
      </div>
    </div>

    <div :if={@active_tab == :notifications}>
      <.dossier_card title="Notifications" subtitle="Discord or Slack webhooks">
        <:field label="Default Webhook">
          <span class={[
            "badge badge-sm",
            if(@default_webhook_kind, do: "badge-success", else: "badge-warning")
          ]}>
            {if @default_webhook_kind, do: "CONFIGURED", else: "NOT SET"}
          </span>
          <span :if={@default_webhook_kind} class="text-xs text-base-content/50 ml-2">
            {if @default_webhook_kind == :slack, do: "Slack", else: "Discord"}
          </span>
          <span :if={!@default_webhook_kind} class="text-xs text-base-content/50 ml-2">
            A Discord or Slack webhook URL: env var DISCORD_WEBHOOK_URL, or the encrypted secret discord / DISCORD_WEBHOOK_OPS
          </span>
        </:field>
        <:field label="Channels">
          <div class="text-xs space-y-1">
            <div>Build start / deploy complete / deploy failed</div>
            <div>Monitoring alerts and recoveries</div>
            <div>Agent analysis findings</div>
          </div>
        </:field>
        <:field label="Fallback">
          <span class="text-xs text-base-content/50">
            Projects with their own webhook URL (Discord or Slack) use that instead
          </span>
        </:field>
      </.dossier_card>
    </div>

    <div :if={@active_tab == :addons} id="addons-tab" class="space-y-6">
      <p class="text-sm opacity-70">
        Add-ons are separate services served under a path on this ops center (the Agents add-on at <code>/agents</code>).
        Each describes itself with a manifest at <code>&lt;base URL&gt;/api/addon/manifest</code>; a healthy one with a UI gets its own sidebar section.
        Health is checked every minute.
      </p>

      <p :if={@addons == []} class="text-sm opacity-60">No add-ons registered.</p>

      <div :if={@addons != []} class="overflow-x-auto">
        <table class="table table-sm">
          <thead>
            <tr>
              <th>Add-on</th>
              <th>Base URL</th>
              <th>State</th>
              <th>Version</th>
              <th>Checked</th>
              <th></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={a <- @addons} id={"addon-#{a.slug}"}>
              <td>
                <span class="font-semibold">{a.name}</span>
                <span class="font-mono text-xs opacity-60 ml-1">{a.slug}</span>
                <div :if={a.source == :env} class="text-xs opacity-60">
                  from CODING_AGENT_URL / CODING_AGENT_TOKEN
                </div>
              </td>
              <td class="font-mono text-xs">
                {a.base_url}
                <div :if={a[:edge_project]} class="opacity-60" title="edge backend serving the mount">
                  edge: be_{a.edge_project}
                </div>
                <div
                  id={"addon-#{a.slug}-mount"}
                  class={["mt-1", mount_class(Addons.mount_status(a))]}
                >
                  {mount_text(Addons.mount_status(a))}
                </div>
              </td>
              <td>
                <span class={["badge badge-sm", addon_state_class(addon_state(a, @addon_status))]}>
                  {addon_state(a, @addon_status)}
                </span>
                <div :if={@addon_status[a.slug][:error]} class="text-xs text-error mt-1">
                  {@addon_status[a.slug].error}
                </div>
              </td>
              <td class="text-xs">{@addon_status[a.slug][:version] || "—"}</td>
              <td class="text-xs">
                {if t = @addon_status[a.slug][:checked_at],
                  do: Calendar.strftime(t, "%H:%M:%S UTC"),
                  else: "—"}
              </td>
              <td class="flex gap-1 justify-end">
                <button
                  :if={a.enabled}
                  type="button"
                  phx-click="check_addon"
                  phx-value-slug={a.slug}
                  class="btn btn-xs btn-outline"
                >
                  Check now
                </button>
                <button
                  :if={a.source == :registry}
                  type="button"
                  phx-click="toggle_addon"
                  phx-value-id={a.id}
                  phx-value-enabled={to_string(!a.enabled)}
                  class="btn btn-xs btn-outline"
                >
                  {if a.enabled, do: "Disable", else: "Enable"}
                </button>
                <button
                  :if={a.source == :registry}
                  type="button"
                  phx-click="delete_addon"
                  phx-value-id={a.id}
                  data-confirm={"Remove the #{a.slug} add-on and its stored token?"}
                  class="btn btn-xs btn-error btn-outline"
                >
                  Delete
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <.dossier_card
        title="Register an add-on"
        subtitle="the token is stored encrypted in the secret store"
      >
        <:actions>
          <.form
            for={@addon_form}
            id="addon-form"
            phx-submit="save_addon"
            class="grid grid-cols-1 md:grid-cols-2 gap-3"
          >
            <.input field={@addon_form[:slug]} label="Slug" placeholder="agents" required />
            <.input field={@addon_form[:name]} label="Name" placeholder="Agents" required />
            <.input
              field={@addon_form[:base_url]}
              label="Base URL"
              placeholder="https://agents.internal:4000"
              required
            />
            <.input
              field={@addon_form[:edge_project]}
              type="select"
              label="Edge project (optional: its backend serves the mount on this host)"
              prompt="none"
              options={@project_slugs}
            />
            <.input
              field={@addon_form[:token]}
              type="password"
              label="Token (the bearer the add-on expects from ops center)"
              value=""
            />
            <div class="md:col-span-2">
              <button type="submit" class="btn btn-sm btn-primary">Register</button>
            </div>
          </.form>
        </:actions>
      </.dossier_card>
    </div>

    <div :if={@active_tab == :api_keys}>
      <div class="grid grid-cols-1 md:grid-cols-2 gap-4 mb-4">
        <.dossier_card title="System API Keys" subtitle="fleet-wide credential posture">
          <:field label="Total Issued">{@system_api_key_status.total}</:field>
          <:field label="Active">
            <span class="text-success">{@system_api_key_status.active}</span>
          </:field>
          <:field label="Revoked">
            <span class="text-error">{@system_api_key_status.revoked}</span>
          </:field>
          <:field label="Expired">
            <span class="text-warning">{@system_api_key_status.expired}</span>
          </:field>
          <:field label="Last Used">{relative_time(@system_api_key_status.last_used_at)}</:field>
          <:field label="Newest Key">
            {relative_time(@system_api_key_status.latest_created_at)}
          </:field>
        </.dossier_card>

        <.dossier_card title="MCP Server" subtitle="agent connection info">
          <:field label="Endpoint">
            {mcp_endpoint_url()}
          </:field>
          <:field label="Protocol">MCP over HTTP (Streamable)</:field>
          <:field label="Auth">Bearer token (API key)</:field>
          <:field label="Tools">
            {length(agent_mcp_tools(@current_user))} read-only
          </:field>
        </.dossier_card>
      </div>

      <div class="alert alert-info text-xs mb-4">
        <span class="hero-information-circle size-5" />
        <span>
          Every API key issued across the fleet. Keys authenticate MCP + API access.
          Revoke stale, compromised, or retired keys here.
        </span>
      </div>

      <div :if={@fleet_api_keys == []}>
        <.empty_state message="No API keys issued" icon_name="hero-key" />
      </div>

      <div :if={@fleet_api_keys != []} class="overflow-x-auto">
        <table class="table table-sm">
          <thead>
            <tr>
              <th class="text-xs tracking-wider uppercase">Owner</th>
              <th class="text-xs tracking-wider uppercase">Label</th>
              <th class="text-xs tracking-wider uppercase">Key Last Used</th>
              <th class="text-xs tracking-wider uppercase">Owner Last Login</th>
              <th class="text-xs tracking-wider uppercase">Created</th>
              <th class="text-xs tracking-wider uppercase">Expires</th>
              <th class="text-xs tracking-wider uppercase">Status</th>
              <th class="text-xs tracking-wider uppercase text-right">Action</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={key <- @fleet_api_keys} class={[key.revoked_at && "opacity-50"]}>
              <td class="text-xs">{key.user && key.user.email}</td>
              <td class="text-xs font-mono text-primary">{key.label || "—"}</td>
              <td class="font-mono text-xs text-base-content/60">
                {relative_time(key.last_used_at)}
              </td>
              <td class="font-mono text-xs text-base-content/60">
                {relative_time(@last_login_by_user[key.user_id])}
              </td>
              <td class="font-mono text-xs text-base-content/60">
                {Calendar.strftime(key.inserted_at, "%Y-%m-%d")}
              </td>
              <td class="font-mono text-xs text-base-content/60">
                {if key.expires_at, do: Calendar.strftime(key.expires_at, "%Y-%m-%d"), else: "—"}
              </td>
              <td>
                <% {status, label} = api_key_status(key) %>
                <span class={["badge badge-sm", api_key_status_class(status)]}>{label}</span>
              </td>
              <td class="text-right">
                <button
                  :if={is_nil(key.revoked_at)}
                  phx-click="revoke_fleet_key"
                  phx-value-id={key.id}
                  data-confirm={"Revoke #{key.label || "this key"} for #{key.user && key.user.email}?"}
                  class="btn btn-error btn-soft btn-xs"
                >
                  REVOKE
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  defp assign_addons(socket) do
    assign(socket,
      addons: Addons.all(),
      addon_status: Addons.status(),
      # B-14: the edge project is picked, not typed (a typo mounted a 503).
      project_slugs: project_slugs(socket.assigns[:current_user]),
      addon_form: socket.assigns[:addon_form] || to_form(%{}, as: :addon)
    )
  end

  # Read as the admin on the page: the select offers what they may see.
  defp project_slugs(actor) do
    OpsCenter.Domain.Project
    |> Ash.read!(actor: actor)
    |> Enum.map(& &1.slug)
    |> Enum.sort()
  rescue
    _ -> []
  end

  defp addon_state(%{enabled: false}, _status), do: "disabled"

  defp addon_state(addon, status), do: to_string((status[addon.slug] || %{status: :unchecked}).status)

  # B-13: where the add-on's links are served, or why they are not.
  defp mount_text({:mounted, mount}), do: "mounted at #{mount}"
  defp mount_text({:not_mounted, :mounts_off}), do: "edge mounts are off (ADDON_EDGE_MOUNTS)"
  defp mount_text({:not_mounted, :no_edge_project}), do: "not mounted: no edge project"

  defp mount_text({:not_mounted, :invalid_path}), do: "not mounted: its mount path must be one segment, like /agents"

  defp mount_text({:not_mounted, :path_taken}), do: "not mounted: its mount path is one of ops center's own pages"

  defp mount_text({:not_mounted, :not_healthy}), do: "not mounted: not healthy"

  defp mount_text({:not_mounted, :unknown_project}), do: "not mounted: its edge project is not a project here"

  defp mount_text({:not_mounted, :edge_not_ready}),
    do: "not mounted: an edge has no paths.map yet; run the haproxy play with haproxy_addon_mounts: true"

  defp mount_class({:mounted, _}), do: "text-success"
  defp mount_class({:not_mounted, :mounts_off}), do: "opacity-60"
  defp mount_class(_), do: "text-warning"

  defp addon_state_class("healthy"), do: "badge-success"
  defp addon_state_class("unhealthy"), do: "badge-error"
  defp addon_state_class(_), do: "badge-ghost"

  defp ansible_config(key, default) do
    config = Application.get_env(:ops_center, OpsCenter.Infrastructure.AnsibleRunner, [])
    Keyword.get(config, key, default)
  end

  defp mcp_endpoint_url do
    endpoint_config = Application.get_env(:ops_center, OpsCenterWeb.Endpoint, [])
    url_config = endpoint_config[:url] || []
    http_config = endpoint_config[:http] || []

    host = url_config[:host] || OpsCenter.Site.public_host()
    scheme = if host == "localhost", do: "http", else: "https"

    port = url_config[:port] || http_config[:port]

    port_suffix =
      case {scheme, port} do
        {_, nil} -> ""
        {"http", 80} -> ""
        {"https", 443} -> ""
        {_, p} -> ":#{p}"
      end

    "#{scheme}://#{host}#{port_suffix}/mcp"
  end

  defp agent_mcp_tools(current_user) do
    AshAi.exposed_tools(
      otp_app: :ops_center,
      actor: current_user,
      tools: OpsCenter.Agent.Policy.read_only_mcp_tools()
    )
  end

  defp load_system_api_key_status(actor) do
    keys =
      case Ash.read(ApiKey, actor: actor, load: [:valid]) do
        {:ok, keys} -> keys
        _ -> []
      end

    %{
      total: length(keys),
      active: Enum.count(keys, &api_key_valid?/1),
      revoked: Enum.count(keys, & &1.revoked_at),
      expired: Enum.count(keys, &api_key_expired?/1),
      last_used_at: keys |> Enum.map(& &1.last_used_at) |> latest_datetime(),
      latest_created_at: keys |> Enum.map(& &1.inserted_at) |> latest_datetime()
    }
  end

  defp api_key_valid?(key), do: is_nil(key.revoked_at) and not api_key_expired?(key)

  defp api_key_expired?(%{expires_at: nil}), do: false

  defp api_key_expired?(%{expires_at: expires_at}), do: DateTime.before?(expires_at, DateTime.utc_now())

  defp load_fleet_api_key_data(actor) do
    keys =
      case Ash.read(ApiKey, actor: actor, load: [:user, :valid]) do
        {:ok, keys} -> Enum.sort_by(keys, & &1.inserted_at, {:desc, DateTime})
        _ -> []
      end

    user_ids = keys |> Enum.map(& &1.user_id) |> Enum.uniq()

    {keys, last_login_by_user(user_ids, actor)}
  end

  defp last_login_by_user([], _actor), do: %{}

  defp last_login_by_user(user_ids, actor) do
    AuthEvent
    |> Ash.Query.filter(event_type in ^@login_event_types and user_id in ^user_ids)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.read(actor: actor)
    |> case do
      {:ok, events} ->
        Enum.reduce(events, %{}, fn ev, acc ->
          Map.put_new(acc, ev.user_id, ev.inserted_at)
        end)

      _ ->
        %{}
    end
  end

  defp api_key_status(%{revoked_at: revoked}) when not is_nil(revoked), do: {:revoked, "REVOKED"}

  defp api_key_status(%{expires_at: exp}) when not is_nil(exp) do
    if DateTime.before?(exp, DateTime.utc_now()) do
      {:expired, "EXPIRED"}
    else
      {:valid, "VALID"}
    end
  end

  defp api_key_status(_), do: {:valid, "VALID"}

  defp api_key_status_class(:valid), do: "badge-success"
  defp api_key_status_class(:revoked), do: "badge-error"
  defp api_key_status_class(:expired), do: "badge-warning"

  defp latest_datetime(datetimes) do
    datetimes
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  defp relative_time(nil), do: "never"

  defp relative_time(%DateTime{} = dt) do
    diff = DateTime.diff(DateTime.utc_now(), dt, :second)

    cond do
      diff < 60 -> "#{diff}s ago"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86_400 -> "#{div(diff, 3600)}h ago"
      true -> "#{div(diff, 86_400)}d ago"
    end
  end

  defp is_admin?(%{platform_role: :admin}), do: true
  defp is_admin?(_), do: false

  defp refresh_github(socket) do
    socket
    |> assign(
      github_app: GitHubApp.info(),
      github_connected: GitHubProvisioner.github_connected?(),
      github_status: GitHubToken.status()
    )
    |> assign_app_permissions()
  end

  # B-54: what the App still needs for the Agents add-on, and where to fix it.
  defp assign_app_permissions(socket) do
    status =
      case socket.assigns[:github_app] do
        %{installed?: true} -> GitHubApp.permission_status()
        _ -> nil
      end

    assign(socket, github_app_permissions: status)
  end

  defp permission_view(:ok), do: %{class: "text-success", text: "All granted", url: nil, link: nil}

  defp permission_view({:update_app, missing, url}),
    do: %{
      class: "text-warning",
      text: "The App doesn't ask for #{missing_text(missing)} yet.",
      url: url,
      link: "Add them on GitHub"
    }

  defp permission_view({:accept, missing, url}),
    do: %{
      class: "text-warning",
      text: "The installation hasn't accepted #{missing_text(missing)}.",
      url: url,
      link: "Review and accept on GitHub"
    }

  defp permission_view({:error, reason}),
    do: %{
      class: "text-base-content/60",
      text: "Couldn't read them from GitHub (#{inspect(reason)}).",
      url: nil,
      link: nil
    }

  defp missing_text(missing), do: Enum.map_join(missing, ", ", fn {k, v} -> "#{k}: #{v}" end)

  defp app_mode?(%{mode: :app}), do: true
  defp app_mode?(_), do: false

  defp rejected?(%{ok?: false}), do: true
  defp rejected?(_), do: false

  defp github_oauth_configured? do
    GitHubClient.configured?()
  end

  # The fleet default wherever it is stored (config or the encrypted secret
  # store), as its kind only: the URL is the credential (B-9).
  defp default_webhook_kind do
    case OpsCenter.Agent.DiscordNotifier.default_webhook_url() do
      nil -> nil
      url -> OpsCenter.Agent.WebhookPayload.kind(url)
    end
  end
end
