defmodule OpsCenterWeb.UsersLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Helpers, only: [format_datetime: 1]

  alias Ash.Error.Changes.InvalidAttribute
  alias OpsCenter.Accounts.User
  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.AutoMembership
  alias OpsCenterWeb.ErrorMessage
  alias OpsCenterWeb.Labels

  @roles ~w(user mission_user admin)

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
         invite_error: nil,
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
    {:noreply,
     assign(socket,
       show_invite_form: true,
       invite_form: %{"email" => "", "role" => "user"},
       invite_error: nil
     )}
  end

  def handle_event("cancel_invite", _params, socket) do
    {:noreply, assign(socket, show_invite_form: false)}
  end

  def handle_event("create_user", %{"invite" => params}, socket) do
    email = String.trim(params["email"] || "")
    admin = socket.assigns.current_user

    socket =
      assign(socket,
        invite_form: %{"email" => email, "role" => params["role"]},
        invite_error: nil
      )

    # B-5405: no password is generated here. The user chooses one through
    # the link in the invitation mail.
    with {:ok, role} <- parse_role(params["role"]),
         :ok <- plausible_address(email),
         {:ok, user} <- User.invite(email, actor: admin) do
      # Admin-invited users are pre-approved. B-5399: a failure after the
      # mail went out is reported, it does not take the page down.
      case complete_invitation(user, role, admin) do
        {:ok, user} ->
          AutoMembership.join_all_projects(user)

          {:noreply,
           socket
           |> reload_users()
           |> assign(show_invite_form: false)
           |> put_flash(:info, invitation_sent(email))}

        {:error, error} ->
          {:noreply,
           socket
           |> reload_users()
           |> put_flash(
             :error,
             ErrorMessage.message(
               error,
               "The invitation to #{email} was sent, but the account is not ready"
             )
           )}
      end
    else
      {:error, :role} ->
        {:noreply, put_flash(socket, :error, "Choose a role: User, Mission user or Admin.")}

      {:error, :address} ->
        {:noreply,
         assign(socket,
           show_invite_form: true,
           invite_error: "Enter an email address, like name@example.org."
         )}

      {:error, error} ->
        if ErrorMessage.field_errors(error, :email) == [] do
          {:noreply, put_flash(socket, :error, invite_error(error, email))}
        else
          {:noreply, assign(socket, show_invite_form: true, invite_error: invite_error(error, email))}
        end
    end
  end

  def handle_event("resend_invitation", %{"id" => id}, socket) do
    user = Enum.find(socket.assigns.users, &(&1.id == id))

    case user && User.resend_invitation(user, actor: socket.assigns.current_user) do
      {:ok, _} ->
        {:noreply, put_flash(socket, :info, invitation_sent(user.email))}

      nil ->
        {:noreply, put_flash(socket, :error, "User not found.")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, invite_error(error, user.email))}
    end
  end

  def handle_event("approve_user", %{"id" => id}, socket) do
    with_user(socket, id, fn user ->
      case User.approve_user(user, actor: socket.assigns.current_user) do
        {:ok, approved_user} ->
          AutoMembership.join_all_projects(approved_user)

          text =
            if user.status == :pending,
              do: "#{user.email} is approved and can sign in.",
              else: "#{user.email} can sign in again."

          {:noreply, socket |> reload_users() |> put_flash(:info, text)}

        {:error, error} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             ErrorMessage.message(error, "#{user.email} was not approved")
           )}
      end
    end)
  end

  def handle_event("reject_user", %{"id" => id}, socket) do
    with_user(socket, id, fn user ->
      case User.reject_user(user, actor: socket.assigns.current_user) do
        {:ok, _} ->
          {:noreply,
           socket
           |> reload_users()
           |> put_flash(:info, "#{user.email} is rejected and cannot sign in.")}

        {:error, error} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             ErrorMessage.message(error, "#{user.email} was not rejected")
           )}
      end
    end)
  end

  # B-5399: ends the user's sessions, API keys and sign-in. Reactivate is
  # approve_user.
  def handle_event("deactivate_user", %{"id" => id}, socket) do
    with_user(socket, id, fn user ->
      case User.deactivate(user, actor: socket.assigns.current_user) do
        {:ok, _} ->
          {:noreply,
           socket
           |> reload_users()
           |> assign(editing_user_id: nil)
           |> put_flash(
             :info,
             "#{user.email} is deactivated. Their sessions and API keys have ended, and they cannot sign in."
           )}

        {:error, error} ->
          {:noreply, put_flash(socket, :error, ErrorMessage.message(error))}
      end
    end)
  end

  def handle_event("set_role", %{"user_id" => id, "role" => role}, socket) do
    with_user(socket, id, fn user ->
      with {:ok, role} <- parse_role(role),
           {:ok, _} <- User.set_role(user, role, actor: socket.assigns.current_user) do
        {:noreply,
         socket
         |> reload_users()
         |> assign(editing_user_id: nil)
         |> put_flash(:info, "#{user.email} now has the role #{Labels.role(role)}.")}
      else
        {:error, :role} ->
          {:noreply, put_flash(socket, :error, "Choose a role: User, Mission user or Admin.")}

        {:error, error} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             ErrorMessage.message(error, "The role of #{user.email} was not changed")
           )}
      end
    end)
  end

  def handle_event("toggle_edit", %{"id" => id}, socket) do
    current = socket.assigns.editing_user_id
    {:noreply, assign(socket, editing_user_id: if(current == id, do: nil, else: id))}
  end

  # Runs `fun` with the user of `id` from the list on the page. An id that is
  # not there (a stale page, a crafted event) gets a message, not a crash.
  defp with_user(socket, id, fun) do
    case Enum.find(socket.assigns.users, &(&1.id == id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "User not found. Reload the page and try again.")}

      user ->
        fun.(user)
    end
  end

  defp parse_role(role) when role in @roles, do: {:ok, String.to_existing_atom(role)}
  defp parse_role(_role), do: {:error, :role}

  defp plausible_address(email) do
    if email =~ ~r/\A[^\s@]+@[^\s@]+\z/, do: :ok, else: {:error, :address}
  end

  defp complete_invitation(user, role, admin) do
    with {:ok, user} <- User.approve_user(user, actor: admin) do
      if role == :user, do: {:ok, user}, else: User.set_role(user, role, actor: admin)
    end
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

  # B-5399: an invitation is open while no password was chosen and the
  # address was never confirmed. An account with a password (a seeded first
  # admin, for example) is not waiting for one, confirmed or not.
  defp invitation_pending?(user) do
    user.status == :active and is_nil(user.hashed_password) and is_nil(user.confirmed_at)
  end

  defp self?(user, current_user), do: user.id == current_user.id

  # Draft wording (B-5399), for the owner's review.
  defp deactivate_confirm(user) do
    "Deactivate #{user.email}? Their sessions and API keys end now and they cannot sign in. " <>
      "You can reactivate the account later; revoked API keys stay revoked."
  end

  defp reject_confirm(user) do
    "Reject #{user.email}? They will not be able to sign in, and their API keys are revoked."
  end

  defp role_confirm(user, current_user) do
    if self?(user, current_user) do
      "Change your own role (#{user.email})? If you give up the Admin role you lose access to this page at once."
    else
      "Change the role of #{user.email}? It takes effect at once."
    end
  end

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
                id={"reject-user-#{user.id}"}
                class="btn btn-error btn-sm flex-1 tracking-wider"
                phx-click="reject_user"
                phx-value-id={user.id}
                data-confirm={reject_confirm(user)}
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
                class={["input input-bordered font-mono", @invite_error && "input-error"]}
                aria-invalid={@invite_error && "true"}
                aria-describedby={@invite_error && "invite-email-error"}
                required
              />
              <p
                :if={@invite_error}
                id="invite-email-error"
                role="alert"
                class="text-error text-xs mt-1"
              >
                {@invite_error}
              </p>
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

    <%!-- Active, rejected and deactivated users --%>
    <div :if={@active_users != []} class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
      <div :for={user <- @active_users} id={"user-#{user.id}"}>
        <.dossier_card title={user.email} subtitle={status_subtitle(user)} class="h-full">
          <:actions>
            <span class={[
              "badge badge-sm uppercase tracking-wider",
              status_badge_class(user.status)
            ]}>
              {Labels.status(user.status)}
            </span>
            <span class={[
              "badge badge-sm uppercase tracking-wider",
              role_badge_class(user.platform_role)
            ]}>
              {Labels.role(user.platform_role)}
            </span>
          </:actions>
          <:field label="Role">{Labels.role(user.platform_role)}</:field>
          <:field label="Status">
            <span class={status_text_class(user.status)}>{Labels.status(user.status)}</span>
          </:field>
          <:field label="2FA">
            <span class={if user.totp_enabled, do: "text-success", else: "text-error/60"}>
              {if user.totp_enabled, do: "On", else: "Off"}
            </span>
          </:field>
          <:field label="Registered">{format_datetime(user.inserted_at)}</:field>
          <:field label="Actions">
            <div class="flex flex-wrap gap-x-3 gap-y-1">
              <button
                :if={user.status == :active}
                class="text-primary/60 hover:text-primary text-[0.6rem] tracking-widest uppercase"
                phx-click="toggle_edit"
                phx-value-id={user.id}
              >
                {if @editing_user_id == user.id, do: "Close", else: "Change role"}
              </button>
              <button
                :if={user.status in [:rejected, :deactivated]}
                id={"reactivate-user-#{user.id}"}
                class="text-success/60 hover:text-success text-[0.6rem] tracking-widest uppercase"
                phx-click="approve_user"
                phx-value-id={user.id}
              >
                Reactivate
              </button>
              <button
                :if={invitation_pending?(user)}
                id={"resend-invitation-#{user.id}"}
                class="text-primary/60 hover:text-primary text-[0.6rem] tracking-widest uppercase"
                phx-click="resend_invitation"
                phx-value-id={user.id}
              >
                Resend invitation
              </button>
              <%!-- B-5399: not for the signed-in admin; the server refuses it too. --%>
              <button
                :if={user.status == :active and not self?(user, @current_user)}
                id={"deactivate-user-#{user.id}"}
                class="text-error/70 hover:text-error text-[0.6rem] tracking-widest uppercase"
                phx-click="deactivate_user"
                phx-value-id={user.id}
                data-confirm={deactivate_confirm(user)}
              >
                Deactivate
              </button>
              <span
                :if={user.status == :active and self?(user, @current_user)}
                class="text-base-content/40 text-[0.6rem] tracking-wider"
              >
                This is you
              </span>
            </div>
          </:field>
        </.dossier_card>
      </div>
    </div>

    <%!-- Inline role editor --%>
    <div :if={@editing_user_id} class="cyber-card p-4 mt-4">
      <% user = Enum.find(@users, &(&1.id == @editing_user_id)) %>
      <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90 mb-3">
        Change the role of {user && user.email}
      </h3>
      <form
        :if={user}
        id={"user-role-form-#{user.id}"}
        phx-submit="set_role"
        class="flex items-center gap-3"
      >
        <input type="hidden" name="user_id" value={user.id} />
        <select class="select select-bordered select-sm" name="role" aria-label="Role">
          <option :for={role <- roles()} value={role} selected={to_string(user.platform_role) == role}>
            {Labels.role(role)}
          </option>
        </select>
        <%!-- B-5393: the role changes on Save, not when the select changes.
             B-5399: Save asks first; the question names the user. --%>
        <button
          type="submit"
          class="btn btn-primary btn-sm tracking-wider"
          data-confirm={role_confirm(user, @current_user)}
        >
          Save
        </button>
        <button
          type="button"
          class="btn btn-ghost btn-sm tracking-wider"
          phx-click="toggle_edit"
          phx-value-id={user.id}
        >
          Close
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

  defp roles, do: @roles

  defp status_subtitle(user) do
    case user.status do
      :active ->
        if invitation_pending?(user), do: "Invited, no password chosen yet", else: "Can sign in"

      :rejected ->
        "Rejected, cannot sign in"

      :deactivated ->
        "Deactivated, cannot sign in"

      :pending ->
        "Waiting for approval"
    end
  end

  defp status_badge_class(:active), do: "badge-success"
  defp status_badge_class(:pending), do: "badge-warning"
  defp status_badge_class(_), do: "badge-error"

  defp status_text_class(:active), do: "text-success"
  defp status_text_class(:pending), do: "text-warning"
  defp status_text_class(_), do: "text-error"

  defp role_badge_class(:admin), do: "badge-primary"
  defp role_badge_class(:mission_user), do: "badge-info"
  defp role_badge_class(_), do: "badge-ghost"
end
