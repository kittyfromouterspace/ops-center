defmodule OpsCenterWeb.SettingsLive do
  @moduledoc """
  System settings: what an admin sets for the whole installation.

  Three tabs (B-5401), each with something to do or to read:

    * Integrations: GitHub, the default chat webhook, add-ons;
    * Access: every API key on the installation (a user's own keys are on
      Account);
    * About: the running version and the MCP endpoint.

  The tab is part of the address (`/settings?tab=access`). The names the
  tabs had before B-5401 still open the tab their content moved to.
  """
  use OpsCenterWeb, :live_view

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Accounts.AuthEvent
  alias OpsCenter.Addons
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.GitHubApp
  alias OpsCenter.Infrastructure.GitHubClient
  alias OpsCenter.Infrastructure.GitHubProvisioner
  alias OpsCenter.Infrastructure.GitHubToken
  alias OpsCenter.RunningVersion
  alias OpsCenterWeb.Labels

  require Ash.Query

  @login_event_types ["login_success", "login_success_magic_link"]

  @tabs %{
    "integrations" => :integrations,
    "access" => :access,
    "about" => :about,
    # Before B-5401.
    "github" => :integrations,
    "notifications" => :integrations,
    "addons" => :integrations,
    "api_keys" => :access,
    "general" => :about,
    "ansible" => :about
  }

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns.current_user

    # B-5398: the role check comes first; the fleet key query is admin data.
    if current_user.platform_role == :admin do
      {fleet_api_keys, last_login_by_user} = load_fleet_api_key_data(current_user)

      {:ok,
       socket
       |> assign(
         page_title: OpsCenterWeb.Nav.title(:settings),
         active_tab: :integrations,
         github_connected: GitHubProvisioner.github_connected?(),
         # B-5293: checked against GitHub (cached); only once connected
         github_status: if(connected?(socket), do: GitHubToken.status()),
         github_app: GitHubApp.info(),
         # B-54: read from GitHub when the Integrations tab opens
         github_app_permissions: nil,
         github_username: GitHubProvisioner.github_username(),
         github_configured: github_oauth_configured?(),
         system_api_key_status: load_system_api_key_status(current_user),
         fleet_api_keys: fleet_api_keys,
         last_login_by_user: last_login_by_user,
         default_webhook_kind: default_webhook_kind(),
         running_version: RunningVersion.current()
       )
       |> assign_addons()}
    else
      {:ok,
       socket
       |> put_flash(:error, "Only an admin can do that.")
       |> push_navigate(to: "/")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = Map.get(@tabs, params["tab"], :integrations)
    socket = assign(socket, active_tab: tab)

    # B-54: what GitHub says about the App's permissions is a request to
    # GitHub, so it is read only for the tab that shows it, once connected.
    socket =
      if tab == :integrations and connected?(socket),
        do: assign_app_permissions(socket),
        else: socket

    {:noreply, socket}
  end

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when is_map_key(@tabs, tab) do
    {:noreply, push_patch(socket, to: ~p"/settings?#{[tab: Map.fetch!(@tabs, tab)]}")}
  end

  def handle_event("change_tab", _params, socket), do: {:noreply, socket}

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
       |> put_flash(:info, "API key revoked.")
       |> assign(
         system_api_key_status: load_system_api_key_status(actor),
         fleet_api_keys: fleet_api_keys,
         last_login_by_user: last_login_by_user
       )}
    else
      _ -> {:noreply, put_flash(socket, :error, "The API key could not be revoked.")}
    end
  end

  def handle_event("disconnect_github", _params, socket) do
    # Delete GitHub secrets
    for key <- ~w(access_token username) do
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
     |> put_flash(:info, "GitHub disconnected.")}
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

  # --- B-5059: add-on registry ---------------------------------------------------

  def handle_event("save_addon", %{"addon" => params}, socket) do
    case Addons.create(params, socket.assigns.current_user) do
      {:ok, addon} ->
        Addons.refresh(addon.slug)

        {:noreply,
         socket
         |> put_flash(:info, "Add-on #{addon.slug} registered.")
         # An empty form for the next one.
         |> assign(addon_form: nil)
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
        {"Integrations", :integrations},
        {"Access", :access},
        {"About", :about}
      ]}
      active_tab={@active_tab}
    />

    <%!-- ═══ Integrations ═══ --%>
    <div :if={@active_tab == :integrations} class="space-y-10">
      <section id="settings-github" class="space-y-4">
        <.section_heading title="GitHub">
          When you add a mission, OpsCenter creates an SSH key pair, adds the public key to the
          mission's repository as a read-only deploy key and creates a push webhook. A push to the
          mission's branch then starts a build and a deployment.
        </.section_heading>

        <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
          <div>
            <.dossier_card title="GitHub account" subtitle="a personal sign-in to GitHub">
              <:field label="Status">
                <span :if={@github_connected && app_mode?(@github_status)} class="text-success">
                  Connected via GitHub App
                </span>
                <span :if={@github_connected && !app_mode?(@github_status)} class="text-success">
                  Connected as {@github_username || "unknown"}
                </span>
                <span :if={!@github_connected} class="text-warning">Not connected</span>
              </:field>
              <:field :if={@github_connected} label="Used for">
                Deploy keys and webhooks
              </:field>
            </.dossier_card>

            <div class="px-1 py-3 space-y-2">
              <p
                :if={@github_connected && rejected?(@github_status)}
                id="github-token-refused"
                class="text-error text-xs"
              >
                GitHub refuses the token: reconnect GitHub.
              </p>

              <div :if={!@github_connected && @github_configured}>
                <%!-- B-1458 (SEC-06): the flow starts at a controller that seeds a
                     one-time state into the session — the URL is no longer
                     pre-built here with a throwaway state. --%>
                <a href="/auth/github/start" id="github-connect" class="btn btn-primary btn-sm">
                  Connect GitHub account
                </a>
                <p class="text-xs text-base-content/60 mt-1">
                  Lets OpsCenter create deploy keys and webhooks on your repositories. GitHub asks
                  for the "repo" scope.
                </p>
              </div>

              <p :if={!@github_configured} id="github-not-configured" class="text-warning text-sm">
                GitHub sign-in is not set up. Set the environment variables GITHUB_CLIENT_ID and
                GITHUB_CLIENT_SECRET, or create a GitHub App.
              </p>

              <button
                :if={@github_connected}
                id="github-disconnect"
                phx-click="disconnect_github"
                data-confirm="Disconnect GitHub? Deploy keys and webhooks that already exist stay on the repositories."
                class="btn btn-outline btn-error btn-sm"
              >
                Disconnect GitHub
              </button>
            </div>
          </div>

          <%!-- B-5294: OpsCenter's own GitHub App (installation tokens) --%>
          <div>
            <.dossier_card title="GitHub App" subtitle="access owned by the organisation">
              <:field :if={@github_app} label="App">
                {@github_app.slug}<span :if={@github_app.owner}> (owner {@github_app.owner})</span>
              </:field>
              <:field :if={@github_app} label="Installation">
                <span :if={@github_app.installed?} class="text-success">
                  Installed on {@github_app.account}
                </span>
                <span :if={!@github_app.installed?} class="text-warning">Not installed yet</span>
              </:field>
              <:field :if={!@github_app} label="Status">No GitHub App yet</:field>
            </.dossier_card>

            <div class="px-1 py-3 space-y-2">
              <%!-- Outside the card: its fields cut long text short. --%>
              <p :if={@github_app_permissions} id="github-app-permissions" class="text-xs">
                <% p = permission_view(@github_app_permissions) %>
                <span class="text-base-content/60">Permissions:</span>
                <span class={p.class}>{p.text}</span>
                <a
                  :if={p.url}
                  href={p.url}
                  target="_blank"
                  rel="noopener"
                  class="link link-primary ml-1"
                >
                  {p.link}
                </a>
              </p>

              <form
                :if={!@github_app}
                id="github-app-form"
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

              <div :if={@github_app} class="flex flex-wrap gap-2">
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
        </div>
      </section>

      <section id="settings-webhooks" class="space-y-4">
        <.section_heading title="Webhooks">
          OpsCenter posts builds, deployments, alerts, recoveries and agent findings to one Discord
          or Slack channel. A mission with its own webhook uses that instead.
        </.section_heading>

        <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
          <.dossier_card title="Default webhook" subtitle="Discord or Slack">
            <:field label="Status">
              <span
                id="default-webhook-status"
                class={[
                  "badge badge-sm",
                  if(@default_webhook_kind, do: "badge-success", else: "badge-warning")
                ]}
              >
                {if @default_webhook_kind, do: "Configured", else: "Not set"}
              </span>
            </:field>
            <:field :if={@default_webhook_kind} label="Kind">
              {if @default_webhook_kind == :slack, do: "Slack", else: "Discord"}
            </:field>
          </.dossier_card>
        </div>

        <p :if={!@default_webhook_kind} id="default-webhook-help" class="text-xs text-base-content/60">
          To set it, store a Discord or Slack webhook address as the secret <code>discord</code>
          / <code>DISCORD_WEBHOOK_OPS</code>
          on <.link navigate={~p"/secrets"} class="link link-primary">Secrets</.link>, or set the environment variable <code>DISCORD_WEBHOOK_URL</code>.
        </p>
      </section>

      <section id="settings-addons" class="space-y-4">
        <.section_heading title="Add-ons">
          An add-on is a separate service shown under a path of this OpsCenter (the Agents add-on at <code>/agents</code>). It describes itself at <code>&lt;base URL&gt;/api/addon/manifest</code>. A healthy add-on with pages gets its own section in the sidebar. Health is checked every minute.
        </.section_heading>

        <p :if={@addons == []} id="addons-empty" class="text-sm text-base-content/60">
          No add-ons yet. Register one below.
        </p>

        <div :if={@addons != []} class="overflow-x-auto">
          <table id="addons" class="table table-sm">
            <thead>
              <tr>
                <th>Add-on</th>
                <th>Base URL</th>
                <th>State</th>
                <th>Version</th>
                <th>Checked</th>
                <th><span class="sr-only">Actions</span></th>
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
                  <div
                    :if={a[:edge_project]}
                    class="opacity-60"
                    title="The edge backend that serves the mount"
                  >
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
                    {addon_state_label(addon_state(a, @addon_status))}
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

        <div id="addon-register" class="max-w-3xl space-y-3 pt-2">
          <div>
            <h3 class="text-sm font-bold tracking-wider text-primary">Register an add-on</h3>
            <p class="text-xs text-base-content/60 mt-0.5">
              The token is stored encrypted, like a secret, and is never shown again.
            </p>
          </div>
          <.form
            for={@addon_form}
            id="addon-form"
            phx-submit="save_addon"
            class="grid grid-cols-1 md:grid-cols-2 gap-x-4 gap-y-1"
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
              label="Edge mission (optional). Its backend serves the add-on's path on this server."
              prompt="None"
              options={@project_slugs}
            />
            <.input
              field={@addon_form[:token]}
              type="password"
              label="Token the add-on expects from OpsCenter"
              value=""
            />
            <div class="md:col-span-2">
              <button type="submit" class="btn btn-sm btn-primary">Register add-on</button>
            </div>
          </.form>
        </div>
      </section>
    </div>

    <%!-- ═══ Access ═══ --%>
    <div :if={@active_tab == :access} id="settings-access" class="space-y-4">
      <.section_heading title="API keys">
        Every API key on this installation. A key signs in to the API and the MCP endpoint as its
        owner. Revoke a key that is stale, leaked or no longer needed. To create a key, or to see
        only your own, go to <.link navigate={~p"/security?tab=api_keys"} class="link link-primary">
          Account, API keys
        </.link>.
      </.section_heading>

      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <.dossier_card title="All API keys" subtitle="every user on this installation">
          <:field label="Total issued">{@system_api_key_status.total}</:field>
          <:field label="Active">
            <span class="text-success">{@system_api_key_status.active}</span>
          </:field>
          <:field label="Revoked">
            <span class="text-error">{@system_api_key_status.revoked}</span>
          </:field>
          <:field label="Expired">
            <span class="text-warning">{@system_api_key_status.expired}</span>
          </:field>
          <:field label="Last used">{relative_time(@system_api_key_status.last_used_at)}</:field>
          <:field label="Newest key">
            {relative_time(@system_api_key_status.latest_created_at)}
          </:field>
        </.dossier_card>
      </div>

      <div :if={@fleet_api_keys == []} id="fleet-api-keys-empty">
        <.empty_state message="No API keys yet." icon_name="hero-key" />
      </div>

      <div :if={@fleet_api_keys != []} class="overflow-x-auto">
        <table id="fleet-api-keys" class="table table-sm">
          <thead>
            <tr>
              <th class="text-xs tracking-wider uppercase">Owner</th>
              <th class="text-xs tracking-wider uppercase">Label</th>
              <th class="text-xs tracking-wider uppercase">Key last used</th>
              <th class="text-xs tracking-wider uppercase">Owner last signed in</th>
              <th class="text-xs tracking-wider uppercase">Created</th>
              <th class="text-xs tracking-wider uppercase">Expires</th>
              <th class="text-xs tracking-wider uppercase">Status</th>
              <th class="text-xs tracking-wider uppercase text-right">
                <span class="sr-only">Actions</span>
              </th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={key <- @fleet_api_keys}
              id={"fleet-key-#{key.id}"}
              class={[key.revoked_at && "opacity-50"]}
            >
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
                  Revoke
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>

    <%!-- ═══ About ═══ --%>
    <div :if={@active_tab == :about} id="settings-about" class="space-y-4">
      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <.dossier_card title="OpsCenter" subtitle="what this installation runs">
          <:field label="Release">
            <span id="about-release">{release_text(@running_version)}</span>
          </:field>
          <:field label="Commit">
            <span id="about-commit">{short_commit(@running_version)}</span>
          </:field>
          <:field label="Build hash">
            <span id="about-build">{@running_version[:artifact] || "—"}</span>
          </:field>
        </.dossier_card>

        <.dossier_card title="MCP endpoint" subtitle="for agents and tools">
          <:field label="Address">
            <span id="about-mcp-endpoint">{mcp_endpoint_url()}</span>
          </:field>
          <:field label="Sign-in">Bearer token (an API key)</:field>
        </.dossier_card>
      </div>

      <p class="text-xs text-base-content/60">
        An agent or tool connects to the MCP endpoint with an API key from <.link
          navigate={~p"/security?tab=api_keys"}
          class="link link-primary"
        >
          Account, API keys
        </.link>.
      </p>
    </div>
    """
  end

  attr :title, :string, required: true
  slot :inner_block

  defp section_heading(assigns) do
    ~H"""
    <div>
      <h2 class="text-base font-bold tracking-wider text-primary">{@title}</h2>
      <p :if={@inner_block != []} class="text-sm text-base-content/60 mt-1 max-w-3xl">
        {render_slot(@inner_block)}
      </p>
    </div>
    """
  end

  defp release_text(%{tag: tag}) when is_binary(tag), do: tag
  defp release_text(%{commit: nil, artifact: nil}), do: "Development checkout"
  defp release_text(_), do: "Untagged build"

  defp short_commit(%{commit: commit}) when is_binary(commit), do: String.slice(commit, 0, 8)
  defp short_commit(_), do: "—"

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
  defp mount_text({:mounted, mount}), do: "Mounted at #{mount}"
  defp mount_text({:not_mounted, :mounts_off}), do: "Edge mounts are off (ADDON_EDGE_MOUNTS)"
  defp mount_text({:not_mounted, :no_edge_project}), do: "Not mounted: no edge mission"

  defp mount_text({:not_mounted, :invalid_path}), do: "Not mounted: its mount path must be one segment, like /agents"

  defp mount_text({:not_mounted, :path_taken}), do: "Not mounted: its mount path is one of OpsCenter's own pages"

  defp mount_text({:not_mounted, :not_healthy}), do: "Not mounted: not healthy"

  defp mount_text({:not_mounted, :unknown_project}), do: "Not mounted: its edge mission is not a mission here"

  defp mount_text({:not_mounted, :edge_not_ready}),
    do: "Not mounted: an edge has no paths.map yet. Run the haproxy play with haproxy_addon_mounts: true"

  defp mount_class({:mounted, _}), do: "text-success"
  defp mount_class({:not_mounted, :mounts_off}), do: "opacity-60"
  defp mount_class(_), do: "text-warning"

  defp addon_state_class("healthy"), do: "badge-success"
  defp addon_state_class("unhealthy"), do: "badge-error"
  defp addon_state_class(_), do: "badge-ghost"

  defp addon_state_label("unchecked"), do: "Not checked yet"
  defp addon_state_label(state), do: Labels.status(state)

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

  defp api_key_status(%{revoked_at: revoked}) when not is_nil(revoked), do: {:revoked, "Revoked"}

  defp api_key_status(%{expires_at: exp}) when not is_nil(exp) do
    if DateTime.before?(exp, DateTime.utc_now()) do
      {:expired, "Expired"}
    else
      {:valid, "Valid"}
    end
  end

  defp api_key_status(_), do: {:valid, "Valid"}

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
