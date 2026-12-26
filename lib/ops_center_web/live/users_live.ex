defmodule OpsCenterWeb.UsersLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Helpers, only: [format_datetime: 1]

  alias OpsCenter.Accounts.User
  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.AutoMembership

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns.current_user

    if current_user.platform_role == :admin do
      users =
        case SafeRead.read(User, actor: socket.assigns.current_user) do
          {:ok, rows} -> rows
          _ -> []
        end

      pending_users = Enum.filter(users, &(&1.status == :pending))
      active_users = Enum.filter(users, &(&1.status != :pending))

      {:ok,
       assign(socket,
         page_title: "Operators",
         users: users,
         pending_users: pending_users,
         active_users: active_users,
         show_invite_form: false,
         invite_form: %{"email" => "", "role" => "user"},
         editing_user_id: nil
       )}
    else
      {:ok,
       socket
       |> put_flash(:error, "INSUFFICIENT CLEARANCE // Admin access required")
       |> push_navigate(to: "/")}
    end
  end

  @impl true
  def handle_event("show_invite", _params, socket) do
    {:noreply, assign(socket, show_invite_form: true, invite_form: %{"email" => "", "role" => "user"})}
  end

  def handle_event("cancel_invite", _params, socket) do
    {:noreply, assign(socket, show_invite_form: false)}
  end

  def handle_event("create_user", %{"invite" => params}, socket) do
    email = String.trim(params["email"])
    role = String.to_existing_atom(params["role"])

    case create_user_with_password(email) do
      {:ok, user} ->
        # Admin-invited users are pre-approved
        {:ok, user} = User.approve_user(user, actor: socket.assigns.current_user)

        if role != :user do
          User.set_role(user, role, actor: socket.assigns.current_user)
        end

        AutoMembership.join_all_projects(user)

        {:noreply,
         socket
         |> reload_users()
         |> assign(show_invite_form: false)
         |> put_flash(:info, "OPERATOR #{email} REGISTERED // STATUS: ACTIVE")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "REGISTRATION FAILED // Identity may already exist")}
    end
  end

  def handle_event("approve_user", %{"id" => id}, socket) do
    user = Enum.find(socket.assigns.users, &(&1.id == id))

    case User.approve_user(user, actor: socket.assigns.current_user) do
      {:ok, approved_user} ->
        AutoMembership.join_all_projects(approved_user)

        {:noreply,
         socket
         |> reload_users()
         |> put_flash(:info, "OPERATOR #{user.email} APPROVED // Access granted")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "APPROVAL FAILED")}
    end
  end

  def handle_event("reject_user", %{"id" => id}, socket) do
    user = Enum.find(socket.assigns.users, &(&1.id == id))

    case User.reject_user(user, actor: socket.assigns.current_user) do
      {:ok, _} ->
        {:noreply,
         socket
         |> reload_users()
         |> put_flash(:info, "OPERATOR #{user.email} REJECTED // Access denied")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "REJECTION FAILED")}
    end
  end

  def handle_event("set_role", %{"user_id" => id, "role" => role}, socket) do
    user = Enum.find(socket.assigns.users, &(&1.id == id))
    role_atom = String.to_existing_atom(role)

    case User.set_role(user, role_atom, actor: socket.assigns.current_user) do
      {:ok, _} ->
        {:noreply,
         socket
         |> reload_users()
         |> assign(editing_user_id: nil)
         |> put_flash(:info, "Clearance of #{user.email} set to #{role}.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "CLEARANCE UPDATE FAILED")}
    end
  end

  def handle_event("toggle_edit", %{"id" => id}, socket) do
    current = socket.assigns.editing_user_id
    {:noreply, assign(socket, editing_user_id: if(current == id, do: nil, else: id))}
  end

  defp reload_users(socket) do
    users =
      case SafeRead.read(User, actor: socket.assigns.current_user) do
        {:ok, rows} -> rows
        _ -> socket.assigns.users
      end

    pending_users = Enum.filter(users, &(&1.status == :pending))
    active_users = Enum.filter(users, &(&1.status != :pending))
    assign(socket, users: users, pending_users: pending_users, active_users: active_users)
  end

  defp create_user_with_password(email) do
    password = generate_temp_password()

    User
    |> Ash.Changeset.for_create(:register_with_password, %{
      email: email,
      password: password,
      password_confirmation: password
    })
    # authz: admin-only page (mount checks :admin); registration has no actor path
    |> Ash.create(authorize?: false)
  end

  defp generate_temp_password do
    16 |> :crypto.strong_rand_bytes() |> Base.encode64(padding: false)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header title="Operators" subtitle="Manage operator accounts and clearance levels">
      <:actions>
        <button class="btn btn-primary btn-sm tracking-wider" phx-click="show_invite">
          <.icon name="hero-user-plus" class="size-4" /> ADD OPERATOR
        </button>
      </:actions>
    </.page_header>

    <%!-- Pending Approvals Section --%>
    <div :if={@pending_users != []} class="mb-6">
      <div class="flex items-center gap-2 mb-3">
        <div class="w-2 h-2 rounded-full bg-warning animate-pulse"></div>
        <h2 class="text-sm font-bold tracking-wider uppercase text-warning">
          Pending Approval ({length(@pending_users)})
        </h2>
      </div>
      <div class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
        <div :for={user <- @pending_users} class="cyber-card p-0 border-warning/30">
          <div class="p-4">
            <div class="flex items-start justify-between mb-3">
              <div>
                <h3 class="font-mono text-sm text-base-content">{user.email}</h3>
                <p class="text-xs text-base-content/50 tracking-wider mt-1">
                  Registered {format_datetime(user.inserted_at)}
                </p>
              </div>
              <span class="badge badge-warning badge-sm uppercase tracking-wider">PENDING</span>
            </div>
            <div class="flex gap-2 mt-3">
              <button
                class="btn btn-success btn-sm flex-1 tracking-wider"
                phx-click="approve_user"
                phx-value-id={user.id}
              >
                <.icon name="hero-check" class="size-4" /> APPROVE
              </button>
              <button
                class="btn btn-error btn-sm flex-1 tracking-wider"
                phx-click="reject_user"
                phx-value-id={user.id}
              >
                <.icon name="hero-x-mark" class="size-4" /> REJECT
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>

    <%!-- Registration Form --%>
    <div :if={@show_invite_form} class="cyber-card p-0 mb-6">
      <div class="p-4">
        <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90">
          // Register New Operator
        </h3>
        <p class="text-xs text-base-content/60 tracking-wider mt-1 mb-3">
          Creates an operator account with a temporary passphrase. The operator is automatically approved.
        </p>
        <.form for={%{}} as={:invite} phx-submit="create_user">
          <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
            <div class="form-control md:col-span-2">
              <label class="label">
                <span class="label-text uppercase text-xs tracking-wider">Identity</span>
              </label>
              <input
                type="email"
                name="invite[email]"
                value={@invite_form["email"]}
                placeholder="operator@example.com"
                class="input input-bordered font-mono"
                required
              />
            </div>
            <div class="form-control">
              <label class="label">
                <span class="label-text uppercase text-xs tracking-wider">Clearance</span>
              </label>
              <select name="invite[role]" class="select select-bordered">
                <option value="user" selected={@invite_form["role"] == "user"}>USER</option>
                <option value="mission_user" selected={@invite_form["role"] == "mission_user"}>
                  MISSION
                </option>
                <option value="admin" selected={@invite_form["role"] == "admin"}>ADMIN</option>
              </select>
            </div>
          </div>
          <div class="flex justify-end gap-2 mt-4">
            <button
              type="button"
              class="btn btn-ghost btn-sm tracking-wider"
              phx-click="cancel_invite"
            >
              CANCEL
            </button>
            <button type="submit" class="btn btn-primary btn-sm tracking-wider">
              REGISTER OPERATOR
            </button>
          </div>
        </.form>
      </div>
    </div>

    <%!-- Active/Rejected Operators Grid --%>
    <div :if={@active_users != []} class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
      <.dossier_card
        :for={user <- @active_users}
        title={user.email}
        subtitle={status_subtitle(user)}
      >
        <:actions>
          <span class={[
            "badge badge-sm uppercase tracking-wider",
            status_badge_class(user.status)
          ]}>
            {user.status}
          </span>
          <span class={[
            "badge badge-sm uppercase tracking-wider",
            role_badge_class(user.platform_role)
          ]}>
            {role_label(user.platform_role)}
          </span>
        </:actions>
        <:field label="Clearance">{role_label(user.platform_role)}</:field>
        <:field label="Status">
          <span class={status_text_class(user.status)}>
            {user.status |> Atom.to_string() |> String.upcase()}
          </span>
        </:field>
        <:field label="2FA">
          <span class={if user.totp_enabled, do: "text-success", else: "text-error/60"}>
            {if user.totp_enabled, do: "ENABLED", else: "DISABLED"}
          </span>
        </:field>
        <:field label="Registered">{format_datetime(user.inserted_at)}</:field>
        <:field label="Actions">
          <div class="flex gap-2">
            <button
              class="text-primary/60 hover:text-primary text-[0.6rem] tracking-widest uppercase"
              phx-click="toggle_edit"
              phx-value-id={user.id}
            >
              {if @editing_user_id == user.id, do: "CLOSE", else: "SET CLEARANCE"}
            </button>
            <button
              :if={user.status == :rejected}
              class="text-success/60 hover:text-success text-[0.6rem] tracking-widest uppercase"
              phx-click="approve_user"
              phx-value-id={user.id}
            >
              REACTIVATE
            </button>
          </div>
        </:field>
      </.dossier_card>
    </div>

    <%!-- Inline role editor --%>
    <div :if={@editing_user_id} class="cyber-card p-4 mt-4">
      <% user = Enum.find(@users, &(&1.id == @editing_user_id)) %>
      <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90 mb-3">
        // Set Clearance for {user && user.email}
      </h3>
      <form
        :if={user}
        id={"user-role-form-#{user.id}"}
        phx-submit="set_role"
        class="flex items-center gap-3"
      >
        <input type="hidden" name="user_id" value={user.id} />
        <select class="select select-bordered select-sm" name="role">
          <option value="user" selected={user.platform_role == :user}>USER</option>
          <option value="mission_user" selected={user.platform_role == :mission_user}>
            MISSION
          </option>
          <option value="admin" selected={user.platform_role == :admin}>ADMIN</option>
        </select>
        <%!-- B-5393: the role changes on Save, not when the select changes. --%>
        <button type="submit" class="btn btn-primary btn-sm tracking-wider">
          SAVE
        </button>
        <button
          type="button"
          class="btn btn-ghost btn-sm tracking-wider"
          phx-click="toggle_edit"
          phx-value-id={user.id}
        >
          CLOSE
        </button>
      </form>
    </div>

    <.empty_state
      :if={@users == []}
      message="No operators registered // Add personnel to initialize"
      icon_name="hero-users"
    />
    """
  end

  defp status_subtitle(user) do
    case user.status do
      :active -> if user.confirmed_at, do: "verified operator", else: "active (unconfirmed)"
      :rejected -> "access denied"
      :pending -> "pending approval"
    end
  end

  defp status_badge_class(:active), do: "badge-success"
  defp status_badge_class(:rejected), do: "badge-error"
  defp status_badge_class(:pending), do: "badge-warning"

  defp status_text_class(:active), do: "text-success"
  defp status_text_class(:rejected), do: "text-error"
  defp status_text_class(:pending), do: "text-warning"

  defp role_label(:admin), do: "ADMIN"
  defp role_label(:mission_user), do: "MISSION"
  defp role_label(:user), do: "USER"
  defp role_label(role), do: role |> Atom.to_string() |> String.upcase()

  defp role_badge_class(:admin), do: "badge-primary"
  defp role_badge_class(:mission_user), do: "badge-info"
  defp role_badge_class(_), do: "badge-ghost"
end
