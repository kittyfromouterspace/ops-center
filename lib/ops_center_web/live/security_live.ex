defmodule OpsCenterWeb.SecurityLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Accounts.AuthEvent
  alias OpsCenter.Accounts.BackupCode
  alias OpsCenter.Accounts.TOTP
  alias OpsCenter.Accounts.User

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user

    {:ok,
     assign(socket,
       page_title: OpsCenterWeb.Nav.title(:security),
       active_tab: :account,
       is_admin: user.platform_role == :admin,
       # API Keys tabs
       api_keys: load_api_keys(user),
       new_api_key: nil,
       new_key_label: "",
       show_revoked_keys: false,
       # Account tab
       password_form:
         to_form(%{"current_password" => "", "password" => "", "password_confirmation" => ""},
           as: "password"
         ),
       password_error: nil,
       # Security tab
       step: :overview,
       totp_enabled: user.totp_enabled,
       totp_secret: nil,
       qr_svg: nil,
       totp_code: "",
       totp_error: nil,
       backup_codes: nil,
       remaining_codes: count_remaining_codes(user.id),
       # Activity tab
       auth_events: []
     )}
  end

  @tabs %{
    "account" => :account,
    "security" => :security,
    "api_keys" => :api_keys,
    "activity" => :activity
  }

  # B-5393: the tab is part of the address, so a reload, a link or a redirect
  # back to this page lands on the same tab.
  @impl true
  def handle_params(params, _uri, socket) do
    tab = Map.get(@tabs, params["tab"], :account)
    socket = assign(socket, active_tab: tab)

    socket =
      if tab == :activity do
        case AuthEvent.list_for_user(socket.assigns.current_user.id) do
          {:ok, events} -> assign(socket, auth_events: events)
          _ -> socket
        end
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when is_map_key(@tabs, tab) do
    {:noreply, push_patch(socket, to: ~p"/security?#{[tab: tab]}")}
  end

  def handle_event("change_tab", _params, socket), do: {:noreply, socket}

  # ── API Keys Tab Events ─────────────────────────────────────────────

  def handle_event("create_api_key", %{"label" => label}, socket) do
    user = socket.assigns.current_user
    label = if String.trim(label) == "", do: "MCP Agent", else: String.trim(label)

    case Ash.create(ApiKey, %{user_id: user.id, label: label},
           action: :create,
           actor: user
         ) do
      {:ok, api_key} ->
        plaintext = api_key.__metadata__.plaintext_api_key

        {:noreply,
         socket
         |> assign(
           api_keys: load_api_keys(user),
           new_api_key: plaintext,
           new_key_label: ""
         )
         |> put_flash(:info, "API key created — copy it now, it won't be shown again")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to create API key")}
    end
  end

  # B-5400: a show-once secret leaves the page only with the acknowledgement
  # from its card ("I have stored it").
  def handle_event("dismiss_new_key", %{"stored" => "true"}, socket) do
    {:noreply, assign(socket, new_api_key: nil)}
  end

  def handle_event("dismiss_new_key", _params, socket), do: {:noreply, not_stored(socket)}

  def handle_event("toggle_revoked_keys", _params, socket) do
    {:noreply, assign(socket, show_revoked_keys: !socket.assigns.show_revoked_keys)}
  end

  def handle_event("revoke_api_key", %{"id" => id}, socket) do
    actor = socket.assigns.current_user

    with {:ok, key} <- Ash.get(ApiKey, id, actor: actor),
         {:ok, _revoked} <-
           key
           |> Ash.Changeset.for_update(:revoke, %{}, actor: actor)
           |> Ash.update(actor: actor) do
      {:noreply,
       socket
       |> assign(api_keys: load_api_keys(actor))
       |> put_flash(:info, "API key revoked")}
    else
      _ ->
        {:noreply, put_flash(socket, :error, "API key not found")}
    end
  end

  # ── Account Tab Events ──────────────────────────────────────────────

  def handle_event("change_password", %{"password" => params}, socket) do
    user = socket.assigns.current_user

    changeset =
      Ash.Changeset.for_update(
        user,
        :change_password,
        %{
          current_password: params["current_password"],
          password: params["password"],
          password_confirmation: params["password_confirmation"]
        },
        actor: socket.assigns.current_user
      )

    case Ash.update(changeset) do
      {:ok, _user} ->
        AuthEvent.log_event(%{
          user_id: user.id,
          event_type: "password_changed",
          metadata: %{}
        })

        {:noreply,
         socket
         |> put_flash(
           :info,
           "Password changed successfully. You will be signed out of other sessions."
         )
         |> assign(
           password_form:
             to_form(%{"current_password" => "", "password" => "", "password_confirmation" => ""},
               as: "password"
             ),
           password_error: nil
         )}

      {:error, changeset} ->
        errors =
          changeset
          |> Ash.Error.to_error_class()
          |> Map.get(:errors, [])
          |> Enum.map_join(", ", fn e -> Map.get(e, :message, "Unknown error") end)

        {:noreply, assign(socket, password_error: errors)}
    end
  end

  # ── Security Tab Events (2FA) ───────────────────────────────────────

  def handle_event("start_setup", _params, socket) do
    secret = TOTP.generate_secret()
    email = socket.assigns.current_user.email
    qr_svg = TOTP.generate_qr_svg(secret, to_string(email))

    # B-5393: the notice that sent the user here ("Set up two-factor
    # authentication to do this.") has done its job.
    {:noreply,
     socket
     |> clear_flash()
     |> assign(
       step: :setup,
       totp_secret: secret,
       qr_svg: qr_svg,
       totp_code: "",
       totp_error: nil
     )}
  end

  def handle_event("cancel_setup", _params, socket) do
    {:noreply,
     assign(socket,
       step: :overview,
       totp_secret: nil,
       qr_svg: nil,
       totp_code: "",
       totp_error: nil
     )}
  end

  def handle_event("verify_setup", %{"code" => code}, socket) do
    code = String.trim(code)

    if TOTP.valid_code?(socket.assigns.totp_secret, code) do
      user = socket.assigns.current_user

      case User.enable_totp(user, socket.assigns.totp_secret,
             actor: socket.assigns.current_user,
             actor: user
           ) do
        {:ok, user} ->
          backup_codes = generate_and_store_backup_codes(user.id)

          AuthEvent.log_event(%{
            user_id: user.id,
            event_type: "totp_enabled",
            metadata: %{}
          })

          # B-5393: keep the updated user (the page checked later codes
          # against the user from before the setup), and count the code just
          # confirmed as this page's step-up confirmation.
          {:noreply,
           socket
           |> assign(:current_user, user)
           |> OpsCenterWeb.StepUp.confirmed()
           |> assign(
             step: :show_backup_codes,
             totp_enabled: true,
             backup_codes: backup_codes,
             remaining_codes: length(backup_codes),
             totp_error: nil
           )}

        {:error, _} ->
          {:noreply, assign(socket, totp_error: "Failed to enable 2FA. Try again.")}
      end
    else
      {:noreply, assign(socket, totp_error: "Invalid code. Please try again.")}
    end
  end

  def handle_event("confirm_backup_codes", %{"stored" => "true"}, socket) do
    {:noreply,
     assign(socket,
       step: :overview,
       backup_codes: nil,
       totp_secret: nil,
       qr_svg: nil
     )}
  end

  def handle_event("confirm_backup_codes", _params, socket), do: {:noreply, not_stored(socket)}

  def handle_event("disable_2fa", _params, socket) do
    {:noreply, assign(socket, step: :confirm_disable)}
  end

  def handle_event("confirm_disable", %{"code" => code}, socket) do
    user = socket.assigns.current_user
    code = String.trim(code)

    if TOTP.valid_code?(user.totp_secret, code) do
      case User.disable_totp(user, actor: user) do
        {:ok, updated} ->
          socket = assign(socket, :current_user, updated)
          delete_backup_codes(user.id)

          AuthEvent.log_event(%{
            user_id: user.id,
            event_type: "totp_disabled",
            metadata: %{}
          })

          {:noreply,
           socket
           |> put_flash(:info, "Two-factor authentication disabled")
           |> assign(
             step: :overview,
             totp_enabled: false,
             remaining_codes: 0
           )}

        {:error, _} ->
          {:noreply, assign(socket, totp_error: "Failed to disable 2FA")}
      end
    else
      {:noreply, assign(socket, totp_error: "Invalid code")}
    end
  end

  def handle_event("cancel_disable", _params, socket) do
    {:noreply, assign(socket, step: :overview, totp_error: nil)}
  end

  def handle_event("regenerate_codes", _params, socket) do
    {:noreply, assign(socket, step: :confirm_regenerate)}
  end

  def handle_event("confirm_regenerate", %{"code" => code}, socket) do
    user = socket.assigns.current_user
    code = String.trim(code)

    if TOTP.valid_code?(user.totp_secret, code) do
      delete_backup_codes(user.id)
      backup_codes = generate_and_store_backup_codes(user.id)

      {:noreply,
       assign(socket,
         step: :show_backup_codes,
         backup_codes: backup_codes,
         remaining_codes: length(backup_codes),
         totp_error: nil
       )}
    else
      {:noreply, assign(socket, totp_error: "Invalid code")}
    end
  end

  def handle_event("cancel_regenerate", _params, socket) do
    {:noreply, assign(socket, step: :overview, totp_error: nil)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:security)}
      subtitle="Your password, two-step sign-in and API keys."
    />

    <.tab_nav
      tabs={[
        {"ACCOUNT", :account},
        {"2FA", :security},
        {"API KEYS", :api_keys},
        {"ACTIVITY LOG", :activity}
      ]}
      active_tab={@active_tab}
    />

    <%!-- ═══ ACCOUNT TAB ═══ --%>
    <div :if={@active_tab == :account} class="max-w-2xl">
      <.dossier_card
        title="Operator Profile"
        subtitle="account credentials"
      >
        <:field label="Email">{@current_user.email}</:field>
        <:field label="Role">{@current_user.platform_role |> to_string() |> String.upcase()}</:field>
        <:field label="Registered">
          {Calendar.strftime(@current_user.inserted_at, "%Y-%m-%d %H:%M")}
        </:field>
        <:field label="2FA">{if @totp_enabled, do: "ENABLED", else: "DISABLED"}</:field>
      </.dossier_card>

      <div class="cyber-card p-6 mt-4">
        <h3 class="text-sm font-bold tracking-wider text-primary mb-4">
          // CHANGE PASSWORD
        </h3>

        <form phx-submit="change_password" class="space-y-4 max-w-sm">
          <div>
            <label class="label text-xs tracking-wider uppercase text-base-content/60">
              Current Password
            </label>
            <input
              type="password"
              name="password[current_password]"
              autocomplete="current-password"
              class="input input-bordered w-full"
              required
            />
          </div>

          <div>
            <label class="label text-xs tracking-wider uppercase text-base-content/60">
              New Password
            </label>
            <input
              type="password"
              name="password[password]"
              autocomplete="new-password"
              minlength="8"
              class="input input-bordered w-full"
              required
            />
            <p class="text-[0.6rem] text-base-content/40 mt-1">Minimum 8 characters</p>
          </div>

          <div>
            <label class="label text-xs tracking-wider uppercase text-base-content/60">
              Confirm New Password
            </label>
            <input
              type="password"
              name="password[password_confirmation]"
              autocomplete="new-password"
              class="input input-bordered w-full"
              required
            />
          </div>

          <p :if={@password_error} class="text-error text-xs">{@password_error}</p>

          <button type="submit" class="btn btn-primary btn-sm">
            UPDATE PASSWORD
          </button>
        </form>
      </div>
    </div>

    <%!-- ═══ SECURITY (2FA) TAB ═══ --%>
    <div :if={@active_tab == :security} class="max-w-2xl">
      <div :if={@step == :overview}>
        <.dossier_card
          title="Two-Factor Authentication"
          subtitle="TOTP via authenticator app"
          status={if @totp_enabled, do: :online, else: :offline}
        >
          <:field label="Status">
            {if @totp_enabled, do: "ENABLED", else: "DISABLED"}
          </:field>
          <:field label="Backup Codes">{@remaining_codes} remaining</:field>
        </.dossier_card>

        <div class="mt-4 flex gap-2">
          <button
            :if={!@totp_enabled}
            phx-click="start_setup"
            class="btn btn-primary btn-sm"
          >
            ENABLE 2FA
          </button>

          <button
            :if={@totp_enabled}
            phx-click="disable_2fa"
            class="btn btn-error btn-soft btn-sm"
          >
            DISABLE 2FA
          </button>

          <button
            :if={@totp_enabled}
            phx-click="regenerate_codes"
            class="btn btn-warning btn-soft btn-sm"
          >
            REGENERATE BACKUP CODES
          </button>
        </div>
      </div>

      <%!-- SETUP FLOW --%>
      <div :if={@step == :setup} class="cyber-card p-6">
        <h3 class="text-sm font-bold tracking-wider text-primary mb-4">
          // ENABLE TWO-FACTOR AUTHENTICATION
        </h3>

        <div class="space-y-4">
          <div class="alert alert-info text-xs">
            <span class="hero-information-circle size-5" />
            <span>
              Scan this QR code with your authenticator app (Google Authenticator, Authy, 1Password, etc.)
            </span>
          </div>

          <div class="flex justify-center p-4 bg-white rounded">
            <.qr_code svg={@qr_svg} />
          </div>

          <div class="text-xs text-base-content/50 text-center">
            Can't scan? Enter this key manually:
            <code class="text-primary font-mono text-xs break-all block mt-1">
              {Base.encode32(@totp_secret, padding: false)}
            </code>
          </div>

          <form phx-submit="verify_setup" class="space-y-3">
            <div>
              <label class="label text-xs tracking-wider uppercase text-base-content/60">
                Enter the 6-digit code from your app
              </label>
              <input
                type="text"
                name="code"
                value={@totp_code}
                placeholder="000000"
                maxlength="6"
                pattern="[0-9]{6}"
                inputmode="numeric"
                autocomplete="one-time-code"
                class="input input-bordered w-full max-w-xs font-mono text-lg tracking-[0.5em] text-center"
                required
              />
            </div>

            <p :if={@totp_error} class="text-error text-xs">{@totp_error}</p>

            <div class="flex gap-2">
              <button type="submit" class="btn btn-primary btn-sm">VERIFY & ENABLE</button>
              <button type="button" phx-click="cancel_setup" class="btn btn-ghost btn-sm">
                CANCEL
              </button>
            </div>
          </form>
        </div>
      </div>

      <%!-- SHOW BACKUP CODES --%>
      <div :if={@step == :show_backup_codes} class="cyber-card p-6">
        <h3 class="text-sm font-bold tracking-wider text-primary mb-4">
          // BACKUP RECOVERY CODES
        </h3>

        <OpsCenterWeb.OneTimeSecret.card
          id="backup-codes"
          title="Backup codes"
          values={@backup_codes}
          hint="Store these codes somewhere safe, apart from your authenticator. Each one signs you in once when you do not have the authenticator. They are shown only this once."
          dismiss="confirm_backup_codes"
          download="opscenter-backup-codes.txt"
        />
      </div>

      <%!-- CONFIRM DISABLE --%>
      <div :if={@step == :confirm_disable} class="cyber-card p-6">
        <h3 class="text-sm font-bold tracking-wider text-error mb-4">
          // DISABLE TWO-FACTOR AUTHENTICATION
        </h3>

        <div class="alert alert-error text-xs mb-4">
          <span class="hero-exclamation-triangle size-5" />
          <span>
            This will remove 2FA from your account. Enter your current TOTP code to confirm.
          </span>
        </div>

        <form phx-submit="confirm_disable" class="space-y-3">
          <input
            type="text"
            name="code"
            placeholder="000000"
            maxlength="6"
            pattern="[0-9]{6}"
            inputmode="numeric"
            autocomplete="one-time-code"
            class="input input-bordered w-full max-w-xs font-mono text-lg tracking-[0.5em] text-center"
            required
          />

          <p :if={@totp_error} class="text-error text-xs">{@totp_error}</p>

          <div class="flex gap-2">
            <button type="submit" class="btn btn-error btn-sm">CONFIRM DISABLE</button>
            <button type="button" phx-click="cancel_disable" class="btn btn-ghost btn-sm">
              CANCEL
            </button>
          </div>
        </form>
      </div>

      <%!-- CONFIRM REGENERATE --%>
      <div :if={@step == :confirm_regenerate} class="cyber-card p-6">
        <h3 class="text-sm font-bold tracking-wider text-warning mb-4">
          // REGENERATE BACKUP CODES
        </h3>

        <div class="alert alert-warning text-xs mb-4">
          <span class="hero-exclamation-triangle size-5" />
          <span>
            This will invalidate all existing backup codes. Enter your TOTP code to confirm.
          </span>
        </div>

        <form phx-submit="confirm_regenerate" class="space-y-3">
          <input
            type="text"
            name="code"
            placeholder="000000"
            maxlength="6"
            pattern="[0-9]{6}"
            inputmode="numeric"
            autocomplete="one-time-code"
            class="input input-bordered w-full max-w-xs font-mono text-lg tracking-[0.5em] text-center"
            required
          />

          <p :if={@totp_error} class="text-error text-xs">{@totp_error}</p>

          <div class="flex gap-2">
            <button type="submit" class="btn btn-warning btn-sm">REGENERATE</button>
            <button type="button" phx-click="cancel_regenerate" class="btn btn-ghost btn-sm">
              CANCEL
            </button>
          </div>
        </form>
      </div>
    </div>

    <%!-- ═══ ACTIVITY LOG TAB ═══ --%>
    <div :if={@active_tab == :activity}>
      <div :if={@auth_events == []}>
        <.empty_state message="No activity recorded" icon_name="hero-clock" />
      </div>

      <div :if={@auth_events != []} class="overflow-x-auto">
        <table class="table table-sm">
          <thead>
            <tr>
              <th class="text-xs tracking-wider uppercase">Event</th>
              <th class="text-xs tracking-wider uppercase">IP Address</th>
              <th class="text-xs tracking-wider uppercase">User Agent</th>
              <th class="text-xs tracking-wider uppercase">Timestamp</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={event <- @auth_events}>
              <td>
                <span class={["badge badge-sm", event_badge_class(event.event_type)]}>
                  {event.event_type |> String.replace("_", " ") |> String.upcase()}
                </span>
              </td>
              <td class="font-mono text-xs text-base-content/60">
                {event.ip_address || "—"}
              </td>
              <td class="text-xs text-base-content/50 max-w-xs truncate">
                {truncate_ua(event.user_agent)}
              </td>
              <td class="font-mono text-xs text-base-content/60">
                {Calendar.strftime(event.inserted_at, "%Y-%m-%d %H:%M:%S")}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>

    <%!-- ═══ API KEYS TAB ═══ --%>
    <div :if={@active_tab == :api_keys}>
      <OpsCenterWeb.OneTimeSecret.card
        :if={@new_api_key}
        id="new-api-key"
        title="New API key"
        values={[@new_api_key]}
        hint="Copy this key now and store it where you keep secrets. It is shown only this once."
        dismiss="dismiss_new_key"
      />

      <div class="grid grid-cols-1 md:grid-cols-2 gap-4 mb-4">
        <div class="cyber-card">
          <div class="px-4 py-2 border-b border-primary/10 bg-primary/[0.03]">
            <span class="text-[0.55rem] text-primary/20 tracking-widest">DOSSIER</span>
          </div>
          <div class="px-4 pt-3 pb-2">
            <h3 class="text-sm font-bold tracking-wider text-primary">Generate Personal API Key</h3>
            <p class="text-[0.6rem] tracking-wider text-base-content/40 uppercase mt-0.5">
              for MCP server and API access
            </p>
          </div>
          <div class="hud-divider mx-4"></div>
          <div class="px-4 py-4">
            <form id="personal-api-key-form" phx-submit="create_api_key" class="flex items-end gap-2">
              <div class="flex-1">
                <label class="text-[0.55rem] tracking-widest text-secondary/60 uppercase">
                  Label
                </label>
                <input
                  id="personal-api-key-label"
                  type="text"
                  name="label"
                  value={@new_key_label}
                  placeholder="e.g. Claude Desktop, CI/CD"
                  class="input input-bordered input-xs w-full bg-base-200/50 border-primary/10"
                />
              </div>
              <button id="generate-personal-api-key" type="submit" class="btn btn-primary btn-xs">
                <.icon name="hero-key" class="size-3" /> Generate
              </button>
            </form>
            <p class="text-[0.55rem] text-base-content/40 mt-2">
              API keys authenticate as your user account. Use the key as a Bearer token
              for MCP and API endpoints.
            </p>
          </div>
        </div>

        <.dossier_card title="Personal Access" subtitle="current account scope">
          <:field label="Owner">{@current_user.email}</:field>
          <:field label="Role">
            {@current_user.platform_role |> to_string() |> String.upcase()}
          </:field>
          <:field label="Active Keys">{Enum.count(@api_keys, &is_nil(&1.revoked_at))}</:field>
          <:field label="Total Issued">{length(@api_keys)}</:field>
        </.dossier_card>
      </div>

      <div class="cyber-card">
        <div class="px-4 py-2 border-b border-primary/10 bg-primary/[0.03]">
          <span class="text-[0.55rem] text-primary/20 tracking-widest">REGISTRY</span>
        </div>
        <div class="px-4 pt-3 pb-2">
          <h3 class="text-sm font-bold tracking-wider text-primary">Personal Keys</h3>
          <p class="text-[0.6rem] tracking-wider text-base-content/40 uppercase mt-0.5">
            issued for this account
          </p>
        </div>
        <div class="hud-divider mx-4"></div>

        <div :if={@api_keys == []} class="px-4 py-6 text-center">
          <p class="text-xs text-base-content/40">No API keys generated yet</p>
        </div>

        <div
          :if={@api_keys != [] and listed_keys(@api_keys, @show_revoked_keys) == []}
          class="px-4 py-6 text-center"
        >
          <p class="text-xs text-base-content/40">No active API keys</p>
        </div>

        <div :if={@api_keys != []} id="personal-api-keys" class="divide-y divide-primary/5">
          <div
            :for={key <- listed_keys(@api_keys, @show_revoked_keys)}
            id={"personal-api-key-#{key.id}"}
            class="px-4 py-3 flex items-center justify-between"
          >
            <div class="flex-1">
              <div class="flex items-center gap-2">
                <span class="text-xs font-mono text-primary">{key.label || "Unlabeled"}</span>
                <span
                  :if={key.revoked_at}
                  class="badge badge-xs badge-error text-[0.5rem]"
                >
                  REVOKED
                </span>
              </div>
              <div class="text-[0.55rem] text-base-content/40 mt-0.5">
                Created {Calendar.strftime(key.inserted_at, "%Y-%m-%d %H:%M")}
                <span :if={key.expires_at}>
                  · Expires {Calendar.strftime(key.expires_at, "%Y-%m-%d")}
                </span>
                <span>
                  · Last used {relative_time(key.last_used_at)}
                </span>
              </div>
            </div>
            <button
              :if={is_nil(key.revoked_at)}
              phx-click="revoke_api_key"
              phx-value-id={key.id}
              data-confirm="Revoke this API key? Any agents using it will lose access immediately."
              class="btn btn-xs btn-ghost text-error/60 hover:text-error"
            >
              Revoke
            </button>
          </div>
        </div>

        <%!-- B-5400: revoked keys stay on record but out of the way. --%>
        <div :if={revoked_count(@api_keys) > 0} class="px-4 py-2 border-t border-primary/5">
          <button
            type="button"
            id="toggle-revoked-keys"
            phx-click="toggle_revoked_keys"
            aria-expanded={to_string(@show_revoked_keys)}
            class="btn btn-xs btn-ghost text-base-content/50"
          >
            {if @show_revoked_keys,
              do: "Hide revoked",
              else: "Show revoked (#{revoked_count(@api_keys)})"}
          </button>
        </div>
      </div>
    </div>
    """
  end

  # ── API Keys (admin) helpers ────────────────────────────────────────

  defp not_stored(socket) do
    put_flash(
      socket,
      :error,
      "Confirm that you have stored it first: it will not be shown again."
    )
  end

  defp listed_keys(keys, true), do: keys
  defp listed_keys(keys, false), do: Enum.filter(keys, &is_nil(&1.revoked_at))

  defp revoked_count(keys), do: Enum.count(keys, & &1.revoked_at)

  defp load_api_keys(user) do
    case Ash.read(ApiKey, actor: user) do
      {:ok, keys} ->
        keys
        |> Enum.filter(&(&1.user_id == user.id))
        |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})

      _ ->
        []
    end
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

  defp event_badge_class(type) do
    case type do
      t
      when t in ["login_success", "login_success_magic_link", "totp_verified", "email_confirmed"] ->
        "badge-success"

      t when t in ["login_failed", "login_failed_unconfirmed", "totp_failed"] ->
        "badge-error"

      t when t in ["totp_enabled", "password_changed", "password_reset"] ->
        "badge-info"

      t when t in ["totp_disabled", "backup_code_used"] ->
        "badge-warning"

      _ ->
        "badge-ghost"
    end
  end

  defp truncate_ua(nil), do: "—"
  defp truncate_ua(ua) when byte_size(ua) > 60, do: String.slice(ua, 0, 60) <> "..."
  defp truncate_ua(ua), do: ua

  defp generate_and_store_backup_codes(user_id) do
    codes = TOTP.generate_backup_codes()

    Enum.each(codes, fn code ->
      BackupCode.create_code(%{
        user_id: user_id,
        code_hash: TOTP.hash_backup_code(code)
      })
    end)

    codes
  end

  defp delete_backup_codes(user_id) do
    case BackupCode.list_for_user(user_id) do
      {:ok, codes} ->
        Enum.each(codes, fn code ->
          # authz: the signed-in user's own backup codes
          Ash.destroy!(code, authorize?: false)
        end)

      _ ->
        :ok
    end
  end

  attr :svg, :string, required: true

  # The SVG is drawn by EQRCode from the otpauth URI. The account's address is
  # encoded in the QR modules; no text of ours or of the user's is in the
  # markup. Annotated here, on the one function that renders it, so the
  # exemption moves with the code (docs/security-sobelow-triage.md).
  # sobelow_skip ["XSS.Raw"]
  defp qr_code(assigns) do
    ~H"""
    <div class="qr-code">{raw(@svg)}</div>
    """
  end

  defp count_remaining_codes(user_id) do
    case BackupCode.list_for_user(user_id) do
      {:ok, codes} -> length(codes)
      _ -> 0
    end
  end
end
