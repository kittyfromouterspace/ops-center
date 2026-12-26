defmodule OpsCenterWeb.UsersLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Helpers, only: [format_datetime: 1]

  alias Ash.Error.Changes.InvalidAttribute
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
         page_title: OpsCenterWeb.Nav.title(:users),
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
    admin = socket.assigns.current_user

    # B-5405: no password is generated here. The operator chooses one through
    # the link in the invitation mail.
    case User.invite(email, actor: admin) do
      {:ok, user} ->
        # Admin-invited users are pre-approved
        {:ok, user} = User.approve_user(user, actor: admin)

        if role != :user do
          User.set_role(user, role, actor: admin)
        end

        AutoMembership.join_all_projects(user)

        {:noreply,
         socket
         |> reload_users()
         |> assign(show_invite_form: false)
         |> put_flash(:info, invitation_sent(email))}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, invite_error(error, email))}
    end
  end

  def handle_event("resend_invitation", %{"id" => id}, socket) do
    user = Enum.find(socket.assigns.users, &(&1.id == id))

    case user && User.resend_invitation(user, actor: socket.assigns.current_user) do
      {:ok, _} ->
        {:noreply, put_flash(socket, :info, invitation_sent(user.email))}

      nil ->
        {:noreply, put_flash(socket, :error, "Operator not found.")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, invite_error(error, user.email))}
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

  # Draft wording (B-5405), for the owner's review.
  defp invitation_sent(email) do
    "Invitation sent to #{email}. They choose their password through the link in the mail."
  end

  defp invite_error(%{errors: errors}, email) when is_list(errors) do
    cond do
      Enum.any?(errors, &match?(%Ash.Error.Changes.InvalidChanges{}, &1)) ->
        "The invitation to #{email} could not be sent, so nothing was changed. Check the mail settings and try again."

      Enum.any?(errors, &match?(%InvalidAttribute{field: :email}, &1)) ->
        "#{email} already has an account, or is not a valid address."

      Enum.any?(errors, &match?(%InvalidAttribute{field: :confirmed_at}, &1)) ->
        "#{email} has already chosen a password. They can use \"Forgot your password?\" on the sign-in page."

      true ->
        "The invitation to #{email} failed."
    end
  end

  defp invite_error(_error, email), do: "The invitation to #{email} failed."

  defp invitation_pending?(user), do: user.status == :active and is_nil(user.confirmed_at)

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:users)}
      subtitle="Who can sign in, and what each role may do."
    >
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
        <p id="invite-help" class="text-xs text-base-content/60 tracking-wider mt-1 mb-3">
          Sends an invitation by email. The operator chooses a password through the link in it; the link
          works once. The account is approved right away.
        </p>
        <.form for={%{}} as={:invite} id="invite-form" phx-submit="create_user">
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
              SEND INVITATION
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
            <button
              :if={invitation_pending?(user)}
              id={"resend-invitation-#{user.id}"}
              class="text-primary/60 hover:text-primary text-[0.6rem] tracking-widest uppercase"
              phx-click="resend_invitation"
              phx-value-id={user.id}
            >
              RESEND INVITATION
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
      :active ->
        if user.confirmed_at, do: "verified operator", else: "invited, no password chosen yet"

      :rejected ->
        "access denied"

      :pending ->
        "pending approval"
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
