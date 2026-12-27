defmodule OpsCenterWeb.SecretsLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Helpers, only: [format_datetime: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.ContainerSecretResolver
  alias OpsCenter.Domain.Secret
  alias OpsCenterWeb.ErrorMessage

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns.current_user

    if current_user.platform_role == :admin do
      mount_admin(socket)
    else
      {:ok,
       socket
       |> put_flash(:error, "Only an admin can do that.")
       |> push_navigate(to: "/")}
    end
  end

  defp mount_admin(socket) do
    secrets = Secret.list_secrets!(actor: socket.assigns.current_user)

    projects =
      case SafeRead.read(OpsCenter.Domain.Project, actor: socket.assigns.current_user) do
        {:ok, rows} -> rows
        _ -> []
      end

    {platform, tenants} = Enum.split_with(projects, & &1.system)
    platform_slugs = platform |> Enum.map(& &1.slug) |> Enum.sort()
    project_slugs = tenants |> Enum.map(& &1.slug) |> Enum.sort()

    first_project = List.first(project_slugs ++ platform_slugs)

    bindings =
      if first_project,
        do:
          [actor: socket.assigns.current_user]
          |> ContainerBinding.list_all!()
          |> Enum.filter(&(&1.project_slug == first_project)),
        else: []

    secrets_by_service = Enum.group_by(secrets, & &1.service)
    service_names = secrets_by_service |> Map.keys() |> Enum.sort()

    {:ok,
     assign(socket,
       page_title: OpsCenterWeb.Nav.title(:secrets),
       active_tab: :secrets,
       secrets: secrets,
       secrets_by_service: secrets_by_service,
       service_names: service_names,
       available_keys: [],
       project_slugs: project_slugs,
       platform_slugs: platform_slugs,
       selected_project: first_project,
       bindings: bindings,
       # Secret form
       show_secret_form: false,
       editing_secret: nil,
       secret_form: %{"service" => "", "key" => "", "value" => "", "description" => ""},
       # Binding form
       resolve_result: nil,
       binding_error: nil,
       show_binding_form: false,
       editing_binding: nil,
       binding_form: %{
         "env_var_name" => "",
         "secret_service" => "",
         "secret_key" => "",
         "description" => ""
       }
     )}
  end

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, active_tab: String.to_existing_atom(tab))}
  end

  # ── Secret events ──────────────────────────────────────────────────

  def handle_event("new_secret", _params, socket) do
    {:noreply,
     assign(socket,
       show_secret_form: true,
       editing_secret: nil,
       secret_form: %{"service" => "", "key" => "", "value" => "", "description" => ""}
     )}
  end

  def handle_event("edit_secret", %{"id" => id}, socket) do
    secret = Enum.find(socket.assigns.secrets, &(&1.id == id))

    {:noreply,
     assign(socket,
       show_secret_form: true,
       editing_secret: secret,
       secret_form: %{
         "service" => secret.service,
         "key" => secret.key,
         "value" => "",
         "description" => secret.description || ""
       }
     )}
  end

  def handle_event("cancel_secret_form", _params, socket) do
    {:noreply, assign(socket, show_secret_form: false, editing_secret: nil)}
  end

  def handle_event("save_secret", %{"secret" => params}, socket) do
    # B-5116: a PEM key keeps its line breaks (LF), or is refused.
    case OpsCenter.SecretValue.normalize(params["value"] || "") do
      {:ok, value} ->
        store_secret(socket, params, value)

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, OpsCenter.SecretValue.error_message(reason))}
    end
  end

  def handle_event("toggle_secret", %{"id" => id}, socket) do
    # B-5399: the result is reported; an id that is not on the page (a stale
    # page) gets a message, not a crash.
    with %{} = secret <- Enum.find(socket.assigns.secrets, &(&1.id == id)),
         {:ok, updated} <-
           secret
           |> Ash.Changeset.for_update(:update, %{is_active: !secret.is_active})
           |> Ash.update(actor: socket.assigns.current_user) do
      state = if updated.is_active, do: "enabled", else: "disabled"

      {:noreply,
       socket
       |> reload_secrets()
       |> put_flash(
         :info,
         "Secret #{secret.service} / #{secret.key} is #{state}. Missions that use it get the change."
       )}
    else
      nil ->
        {:noreply, put_flash(socket, :error, "Secret not found. Reload the page and try again.")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, ErrorMessage.message(error, "The secret was not changed"))}
    end
  end

  def handle_event("delete_secret", %{"id" => id}, socket) do
    with %{} = secret <- Enum.find(socket.assigns.secrets, &(&1.id == id)),
         :ok <- Ash.destroy(secret, actor: socket.assigns.current_user) do
      {:noreply,
       socket
       |> reload_secrets()
       |> put_flash(
         :info,
         "Secret #{secret.service} / #{secret.key} is deleted. Missions that used it get the change."
       )}
    else
      nil ->
        {:noreply, put_flash(socket, :error, "Secret not found. Reload the page and try again.")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, ErrorMessage.message(error, "The secret was not deleted"))}
    end
  end

  # ── Binding events ─────────────────────────────────────────────────

  def handle_event("select_project", %{"slug" => slug}, socket) do
    bindings =
      [actor: socket.assigns.current_user]
      |> ContainerBinding.list_all!()
      |> Enum.filter(&(&1.project_slug == slug))

    {:noreply,
     assign(socket,
       selected_project: slug,
       bindings: bindings,
       resolve_result: nil,
       binding_error: nil
     )}
  end

  def handle_event("new_binding", _params, socket) do
    {:noreply,
     assign(socket,
       show_binding_form: true,
       binding_error: nil,
       editing_binding: nil,
       available_keys: [],
       binding_form: %{
         "env_var_name" => "",
         "secret_service" => "",
         "secret_key" => "",
         "description" => ""
       }
     )}
  end

  def handle_event("edit_binding", %{"id" => id}, socket) do
    binding = Enum.find(socket.assigns.bindings, &(&1.id == id))

    {:noreply,
     assign(socket,
       show_binding_form: true,
       binding_error: nil,
       editing_binding: binding,
       available_keys: keys_for_service(socket.assigns.secrets_by_service, binding.secret_service),
       binding_form: %{
         "env_var_name" => binding.env_var_name,
         "secret_service" => binding.secret_service,
         "secret_key" => binding.secret_key,
         "description" => binding.description || ""
       }
     )}
  end

  def handle_event("binding_form_changed", %{"binding" => params}, socket) do
    service = params["secret_service"]
    available_keys = keys_for_service(socket.assigns.secrets_by_service, service)

    # Reset secret_key if the service changed and current key isn't in the new list
    secret_key =
      if params["secret_key"] in available_keys,
        do: params["secret_key"],
        else: ""

    {:noreply,
     assign(socket,
       available_keys: available_keys,
       binding_form: %{
         "env_var_name" => params["env_var_name"] || "",
         "secret_service" => service || "",
         "secret_key" => secret_key,
         "description" => params["description"] || ""
       }
     )}
  end

  def handle_event("clear_resolve_result", _params, socket) do
    {:noreply, assign(socket, resolve_result: nil)}
  end

  def handle_event("cancel_binding_form", _params, socket) do
    {:noreply, assign(socket, show_binding_form: false, editing_binding: nil)}
  end

  def handle_event("save_binding", %{"binding" => params}, socket) do
    result =
      if socket.assigns.editing_binding do
        socket.assigns.editing_binding
        |> Ash.Changeset.for_update(:update, %{
          env_var_name: params["env_var_name"],
          secret_service: params["secret_service"],
          secret_key: params["secret_key"],
          description: params["description"]
        })
        |> Ash.update(actor: socket.assigns.current_user)
      else
        # B-5399: no bang call; an invalid entry is reported below.
        ContainerBinding.create_binding(
          %{
            project_slug: socket.assigns.selected_project,
            env_var_name: params["env_var_name"],
            secret_service: params["secret_service"],
            secret_key: params["secret_key"],
            description: params["description"]
          },
          actor: socket.assigns.current_user
        )
      end

    case result do
      {:ok, _} ->
        bindings = reload_bindings(socket.assigns.selected_project, socket.assigns.current_user)

        {:noreply,
         socket
         |> assign(
           bindings: bindings,
           show_binding_form: false,
           editing_binding: nil,
           binding_error: nil,
           resolve_result: nil
         )
         |> put_flash(:info, "Binding saved. The missions using it restart with the new value.")}

      {:error, error} ->
        # B-5396: said in the form, which stays open with what was typed.
        {:noreply,
         assign(socket,
           binding_error: ErrorMessage.message(error, "The environment variable was not saved"),
           binding_form: Map.merge(socket.assigns.binding_form, params)
         )}
    end
  end

  def handle_event("toggle_binding", %{"id" => id}, socket) do
    with %{} = binding <- Enum.find(socket.assigns.bindings, &(&1.id == id)),
         {:ok, updated} <-
           binding
           |> Ash.Changeset.for_update(:update, %{is_active: !binding.is_active})
           |> Ash.update(actor: socket.assigns.current_user) do
      bindings = reload_bindings(socket.assigns.selected_project, socket.assigns.current_user)
      state = if updated.is_active, do: "enabled", else: "disabled"

      {:noreply,
       socket
       |> assign(bindings: bindings)
       |> put_flash(
         :info,
         "Environment variable #{binding.env_var_name} is #{state}. The mission gets the change."
       )}
    else
      nil ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Environment variable not found. Reload the page and try again."
         )}

      {:error, error} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           ErrorMessage.message(error, "The environment variable was not changed")
         )}
    end
  end

  def handle_event("delete_binding", %{"id" => id}, socket) do
    with %{} = binding <- Enum.find(socket.assigns.bindings, &(&1.id == id)),
         :ok <- Ash.destroy(binding, actor: socket.assigns.current_user) do
      bindings = reload_bindings(socket.assigns.selected_project, socket.assigns.current_user)

      {:noreply,
       socket
       |> assign(bindings: bindings, resolve_result: nil)
       |> put_flash(
         :info,
         "Environment variable #{binding.env_var_name} is deleted. The mission gets the change."
       )}
    else
      nil ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Environment variable not found. Reload the page and try again."
         )}

      {:error, error} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           ErrorMessage.message(error, "The environment variable was not deleted")
         )}
    end
  end

  def handle_event("resolve_secrets", _params, socket) do
    # B-5396: the result is shown on the page (a flash was easy to miss and
    # said only a count). Names and yes/no; a value never leaves the resolver.
    slug = socket.assigns.selected_project
    resolved = slug |> ContainerSecretResolver.resolve() |> Map.keys() |> MapSet.new()

    rows =
      socket.assigns.bindings
      |> Enum.filter(& &1.is_active)
      |> Enum.map(&{&1.env_var_name, MapSet.member?(resolved, &1.env_var_name)})
      |> Enum.sort()

    {:noreply, assign(socket, resolve_result: rows)}
  end

  defp resolve_summary([]), do: "This mission has no active environment variables to resolve."

  defp resolve_summary(rows) do
    "#{Enum.count(rows, &elem(&1, 1))} of #{length(rows)} environment variables resolve to a stored secret."
  end

  defp reload_bindings(project_slug, user) do
    [actor: user]
    |> ContainerBinding.list_all!()
    |> Enum.filter(&(&1.project_slug == project_slug))
  end

  defp store_secret(socket, params, value) do
    case Secret.set_secret(
           params["service"],
           params["key"],
           value,
           params["description"],
           actor: socket.assigns.current_user
         ) do
      # The generic action returns :ok (B-5106 found the page crashing on it).
      ok when ok == :ok or (is_tuple(ok) and elem(ok, 0) == :ok) ->
        {:noreply,
         socket
         |> reload_secrets()
         |> assign(show_secret_form: false, editing_secret: nil)
         |> put_flash(:info, "Secret saved. The missions using it restart with the new value.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "FAILED TO STORE CRYPTO KEY")}
    end
  end

  defp reload_secrets(socket) do
    secrets = Secret.list_secrets!(actor: socket.assigns.current_user)
    secrets_by_service = Enum.group_by(secrets, & &1.service)
    service_names = secrets_by_service |> Map.keys() |> Enum.sort()

    assign(socket,
      secrets: secrets,
      secrets_by_service: secrets_by_service,
      service_names: service_names
    )
  end

  defp keys_for_service(secrets_by_service, service) when is_binary(service) and service != "" do
    secrets_by_service
    |> Map.get(service, [])
    |> Enum.map(& &1.key)
    |> Enum.sort()
  end

  defp keys_for_service(_, _), do: []

  # ── Render ─────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:secrets)}
      subtitle="Encrypted values and the environment variables that use them."
    />

    <.tab_nav
      tabs={[{"STORED KEYS", :secrets}, {"CONTAINER BINDINGS", :bindings}]}
      active_tab={@active_tab}
    />

    <%!-- Stored Keys Tab --%>
    <div :if={@active_tab == :secrets}>
      <div class="flex justify-between items-center mb-4">
        <p class="text-sm text-base-content/60 tracking-wider">
          Keys are encrypted at rest using AES-256-GCM.
        </p>
        <button class="btn btn-primary btn-sm tracking-wider" phx-click="new_secret">
          <.icon name="hero-plus" class="size-4" /> ADD KEY
        </button>
      </div>

      <%!-- Secret Form --%>
      <div :if={@show_secret_form} class="cyber-card p-0 mb-6">
        <div class="p-4">
          <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90">
            {if @editing_secret, do: "// Update Crypto Key", else: "// Add New Crypto Key"}
          </h3>
          <.form for={%{}} as={:secret} phx-submit="save_secret" class="mt-3">
            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div class="form-control">
                <label class="label">
                  <span class="label-text uppercase text-xs tracking-wider">Service</span>
                </label>
                <input
                  type="text"
                  name="secret[service]"
                  value={@secret_form["service"]}
                  placeholder="e.g. postgres, redis, app"
                  class="input input-bordered font-mono"
                  required
                  readonly={@editing_secret != nil}
                />
              </div>
              <div class="form-control">
                <label class="label">
                  <span class="label-text uppercase text-xs tracking-wider">Key</span>
                </label>
                <input
                  type="text"
                  name="secret[key]"
                  value={@secret_form["key"]}
                  placeholder="e.g. ADMIN_PASSWORD, API_KEY"
                  class="input input-bordered font-mono"
                  required
                  readonly={@editing_secret != nil}
                />
              </div>
              <div class="form-control">
                <label class="label">
                  <span class="label-text uppercase text-xs tracking-wider">Value</span>
                </label>
                <%!-- B-5116: multi-line, so a pasted key keeps its line breaks
                     (a single-line input drops them). Masked like a password
                     field; no spellcheck or autocomplete, so the browser keeps
                     the value to itself. --%>
                <textarea
                  name="secret[value]"
                  rows="3"
                  placeholder={if @editing_secret, do: "Enter new value", else: "Secret value"}
                  class="textarea textarea-bordered font-mono secret-value-masked"
                  style="-webkit-text-security: disc;"
                  autocomplete="off"
                  spellcheck="false"
                  autocapitalize="off"
                  required
                >{@secret_form["value"]}</textarea>
              </div>
              <div class="form-control">
                <label class="label">
                  <span class="label-text uppercase text-xs tracking-wider">Description</span>
                </label>
                <input
                  type="text"
                  name="secret[description]"
                  value={@secret_form["description"]}
                  placeholder="Optional description"
                  class="input input-bordered"
                />
              </div>
            </div>
            <div class="flex justify-end gap-2 mt-4">
              <button
                type="button"
                class="btn btn-ghost btn-sm tracking-wider"
                phx-click="cancel_secret_form"
              >
                CANCEL
              </button>
              <button type="submit" class="btn btn-primary btn-sm tracking-wider">
                {if @editing_secret, do: "UPDATE", else: "STORE"}
              </button>
            </div>
          </.form>
        </div>
      </div>

      <%!-- Keys Table --%>
      <div :if={@secrets != []} class="overflow-x-auto">
        <table class="table table-zebra">
          <thead>
            <tr>
              <th class="uppercase text-xs tracking-wider">Service</th>
              <th class="uppercase text-xs tracking-wider">Key</th>
              <th class="uppercase text-xs tracking-wider">Description</th>
              <th class="uppercase text-xs tracking-wider">Status</th>
              <th class="uppercase text-xs tracking-wider">Updated</th>
              <th class="uppercase text-xs tracking-wider">Actions</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={secret <- @secrets}>
              <td class="font-medium text-primary/80 tracking-wider">{secret.service}</td>
              <td class="font-mono text-sm">{secret.key}</td>
              <td class="text-sm text-base-content/70">{secret.description || "---"}</td>
              <td>
                <span class={[
                  "badge badge-sm uppercase tracking-wider",
                  (secret.is_active && "badge-success") || "badge-ghost"
                ]}>
                  {if secret.is_active, do: "ACTIVE", else: "INACTIVE"}
                </span>
              </td>
              <td class="font-mono text-xs text-base-content/60">
                {format_datetime(secret.updated_at)}
              </td>
              <td>
                <div class="flex gap-1">
                  <button
                    class="btn btn-xs btn-ghost tracking-wider"
                    phx-click="edit_secret"
                    phx-value-id={secret.id}
                  >
                    EDIT
                  </button>
                  <button
                    class="btn btn-xs btn-ghost tracking-wider"
                    id={"secret-toggle-#{secret.id}"}
                    phx-click="toggle_secret"
                    phx-value-id={secret.id}
                    data-confirm={
                      secret.is_active &&
                        "Disable the secret #{secret.service} / #{secret.key}? Missions that use it lose the value at their next configuration update."
                    }
                  >
                    {if secret.is_active, do: "DISABLE", else: "ENABLE"}
                  </button>
                  <button
                    class="btn btn-xs btn-ghost text-error tracking-wider"
                    phx-click="delete_secret"
                    phx-value-id={secret.id}
                    data-confirm={"Delete the secret #{secret.service} / #{secret.key}? Its value cannot be recovered, and missions that use it lose it."}
                  >
                    DESTROY
                  </button>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <div :if={@secrets == []} id="secrets-empty">
        <.empty_state
          message="No secrets yet."
          icon_name="hero-key"
        >
          <:action>
            Add the first one with the button above this list. A mission then gets it as an
            environment variable, on the other tab.
          </:action>
        </.empty_state>
      </div>
    </div>

    <%!-- Container Bindings Tab --%>
    <div :if={@active_tab == :bindings}>
      <%!-- Mission selector --%>
      <div class="flex flex-wrap items-center gap-3 mb-4">
        <span class="text-sm font-medium uppercase tracking-wider">Mission:</span>
        <div class="flex gap-1 flex-wrap">
          <button
            :for={slug <- @project_slugs}
            class={[
              "btn btn-sm tracking-wider",
              (@selected_project == slug && "btn-primary") || "btn-ghost"
            ]}
            phx-click="select_project"
            phx-value-slug={slug}
          >
            {slug}
          </button>
        </div>
      </div>

      <div
        :if={@platform_slugs != []}
        id="platform-targets"
        class="flex flex-wrap items-center gap-3 mb-4"
      >
        <span class="text-sm font-medium uppercase tracking-wider">Platform:</span>
        <div class="flex gap-1 flex-wrap">
          <button
            :for={slug <- @platform_slugs}
            class={[
              "btn btn-sm tracking-wider",
              (@selected_project == slug && "btn-primary") || "btn-ghost"
            ]}
            phx-click="select_project"
            phx-value-slug={slug}
          >
            {slug}
          </button>
        </div>
      </div>

      <p :if={@selected_project in @platform_slugs} class="text-sm text-warning mb-4">
        This is part of OpsCenter itself. A changed binding restarts it. While the project is
        paused, bindings are saved but not applied.
      </p>

      <div :if={@selected_project} class="flex justify-between items-center mb-4">
        <p class="text-sm text-base-content/60 tracking-wider">
          Map crypto keys to environment variables for
          <span class="font-medium text-primary/80">{@selected_project}</span> containers.
        </p>
        <div class="flex gap-2">
          <button
            id="test-resolve"
            class="btn btn-ghost btn-sm tracking-wider"
            phx-click="resolve_secrets"
          >
            <.icon name="hero-play" class="size-4" /> Test resolve
          </button>
          <button class="btn btn-primary btn-sm tracking-wider" phx-click="new_binding">
            <.icon name="hero-plus" class="size-4" /> ADD BINDING
          </button>
        </div>
      </div>

      <%!-- B-5396: what "Test resolve" found. Names only, never a value. --%>
      <div :if={@resolve_result && @selected_project} id="resolve-result" class="cyber-card p-4 mb-6">
        <div class="flex items-start justify-between gap-4">
          <div>
            <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90">Test result</h3>
            <p id="resolve-summary" class="text-sm text-base-content/70 mt-1">
              {resolve_summary(@resolve_result)}
            </p>
          </div>
          <.button
            type="button"
            variant="ghost"
            size="xs"
            phx-click="clear_resolve_result"
            aria-label="Close test result"
          >
            <.icon name="hero-x-mark" class="size-4" />
          </.button>
        </div>
        <ul :if={@resolve_result != []} class="mt-3 space-y-1 text-sm">
          <li
            :for={{name, ok?} <- @resolve_result}
            data-resolves={to_string(ok?)}
            class="flex items-center gap-2"
          >
            <span class={["badge badge-sm", (ok? && "badge-success") || "badge-error"]}>
              {if ok?, do: "Resolves", else: "Does not resolve"}
            </span>
            <span class="font-mono">{name}</span>
            <span :if={!ok?} class="text-base-content/60">
              The secret is missing, inactive or cannot be decrypted.
            </span>
          </li>
        </ul>
      </div>

      <%!-- Binding Form --%>
      <div :if={@show_binding_form && @selected_project} class="cyber-card p-0 mb-6">
        <div class="p-4">
          <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90">
            {if @editing_binding, do: "// Edit Binding", else: "// New Binding"}
          </h3>
          <.form
            for={%{}}
            as={:binding}
            id="binding-form"
            phx-submit="save_binding"
            phx-change="binding_form_changed"
            class="mt-3"
          >
            <p
              :if={@binding_error}
              id="binding-form-error"
              role="alert"
              class="text-sm text-error mb-3"
            >
              {@binding_error}
            </p>
            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div class="form-control">
                <label class="label">
                  <span class="label-text uppercase text-xs tracking-wider">
                    Environment Variable
                  </span>
                </label>
                <input
                  type="text"
                  name="binding[env_var_name]"
                  value={@binding_form["env_var_name"]}
                  placeholder="e.g. DATABASE_PASSWORD"
                  class="input input-bordered font-mono"
                  pattern="[A-Za-z_][A-Za-z0-9_\-]*"
                  title="Letters, digits, underscores and hyphens; starts with a letter or an underscore."
                  required
                />
              </div>
              <div class="form-control">
                <label class="label">
                  <span class="label-text uppercase text-xs tracking-wider">Description</span>
                </label>
                <input
                  type="text"
                  name="binding[description]"
                  value={@binding_form["description"]}
                  placeholder="Optional description"
                  class="input input-bordered"
                />
              </div>
              <div class="form-control">
                <label class="label">
                  <span class="label-text uppercase text-xs tracking-wider">Secret Service</span>
                </label>
                <select
                  name="binding[secret_service]"
                  class="select select-bordered"
                  required
                >
                  <option value="" disabled selected={@binding_form["secret_service"] == ""}>
                    Select a service...
                  </option>
                  <option
                    :for={svc <- @service_names}
                    value={svc}
                    selected={@binding_form["secret_service"] == svc}
                  >
                    {svc}
                  </option>
                </select>
              </div>
              <div class="form-control">
                <label class="label">
                  <span class="label-text uppercase text-xs tracking-wider">Secret Key</span>
                </label>
                <select
                  name="binding[secret_key]"
                  class="select select-bordered"
                  required
                  disabled={@available_keys == []}
                >
                  <option value="" disabled selected={@binding_form["secret_key"] == ""}>
                    {if @available_keys == [],
                      do: "Select a service first...",
                      else: "Select a key..."}
                  </option>
                  <option
                    :for={key <- @available_keys}
                    value={key}
                    selected={@binding_form["secret_key"] == key}
                  >
                    {key}
                  </option>
                </select>
              </div>
            </div>
            <div class="flex justify-end gap-2 mt-4">
              <button
                type="button"
                class="btn btn-ghost btn-sm tracking-wider"
                phx-click="cancel_binding_form"
              >
                CANCEL
              </button>
              <button type="submit" class="btn btn-primary btn-sm tracking-wider">
                {if @editing_binding, do: "UPDATE", else: "STORE"}
              </button>
            </div>
          </.form>
        </div>
      </div>

      <%!-- Bindings Table --%>
      <div :if={@bindings != [] && @selected_project} class="overflow-x-auto">
        <table class="table table-zebra">
          <thead>
            <tr>
              <th class="uppercase text-xs tracking-wider">Env Variable</th>
              <th class="uppercase text-xs tracking-wider">Key Source</th>
              <th class="uppercase text-xs tracking-wider">Description</th>
              <th class="uppercase text-xs tracking-wider">Status</th>
              <th class="uppercase text-xs tracking-wider">Actions</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={binding <- @bindings}>
              <td class="font-mono text-sm font-medium text-primary/80">{binding.env_var_name}</td>
              <td class="text-sm">
                <span class="font-medium tracking-wider">{binding.secret_service}</span>
                <span class="text-base-content/50"> / </span>
                <span class="font-mono">{binding.secret_key}</span>
              </td>
              <td class="text-sm text-base-content/70">{binding.description || "---"}</td>
              <td>
                <span class={[
                  "badge badge-sm uppercase tracking-wider",
                  (binding.is_active && "badge-success") || "badge-ghost"
                ]}>
                  {if binding.is_active, do: "ACTIVE", else: "INACTIVE"}
                </span>
              </td>
              <td>
                <div class="flex gap-1">
                  <button
                    class="btn btn-xs btn-ghost tracking-wider"
                    phx-click="edit_binding"
                    phx-value-id={binding.id}
                  >
                    EDIT
                  </button>
                  <button
                    class="btn btn-xs btn-ghost tracking-wider"
                    id={"binding-toggle-#{binding.id}"}
                    phx-click="toggle_binding"
                    phx-value-id={binding.id}
                    data-confirm={
                      binding.is_active &&
                        "Disable the environment variable #{binding.env_var_name}? The mission loses it at its next configuration update."
                    }
                  >
                    {if binding.is_active, do: "DISABLE", else: "ENABLE"}
                  </button>
                  <button
                    class="btn btn-xs btn-ghost text-error tracking-wider"
                    phx-click="delete_binding"
                    phx-value-id={binding.id}
                    data-confirm={"Delete the environment variable #{binding.env_var_name}? The mission loses it at its next configuration update."}
                  >
                    DESTROY
                  </button>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <div :if={@bindings == [] && @selected_project} id="bindings-empty">
        <.empty_state
          message={"No environment variables for #{@selected_project} yet."}
          icon_name="hero-link"
        >
          <:action>Add the first one with the button above this list.</:action>
        </.empty_state>
      </div>
      <div :if={@project_slugs == []} id="bindings-no-missions">
        <.empty_state
          message="No missions yet."
          icon_name="hero-folder"
        >
          <:action>
            An environment variable belongs to a mission.
            <.link navigate={~p"/missions"} class="link link-primary">Add a mission first</.link>
          </:action>
        </.empty_state>
      </div>
    </div>
    """
  end
end
