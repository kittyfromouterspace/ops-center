defmodule OpsCenter.Accounts.User do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAuthentication]

  alias AshAuthentication.Strategy.Password.HashPasswordChange
  alias AshAuthentication.Strategy.Password.PasswordConfirmationValidation
  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Accounts.User.Changes.RevokeAccess
  alias OpsCenter.Accounts.User.Changes.SendInvitation
  alias OpsCenter.Accounts.User.Validations.KeepsAnAdmin
  alias OpsCenter.Accounts.User.Validations.NotSelf

  authentication do
    add_ons do
      log_out_everywhere do
        apply_on_password_change? true
      end

      confirmation :confirm_new_user do
        monitor_fields [:email]
        confirm_on_create? true
        confirm_on_update? false
        require_interaction? true
        confirmed_at_field :confirmed_at
        auto_confirm_actions [:sign_in_with_magic_link, :reset_password_with_token]
        sender OpsCenter.Accounts.User.Senders.SendNewUserConfirmationEmail
      end
    end

    tokens do
      enabled? true
      token_resource OpsCenter.Accounts.Token
      signing_secret OpsCenter.Secrets
      store_all_tokens? true
      require_token_presence_for_authentication? true
    end

    strategies do
      password :password do
        identity_field :email
        # Signup disabled: no public registration via this strategy (the inline
        # register form and POST route disappear with it). Admins create
        # operators on /users via register_with_password directly.
        registration_enabled? false
        hash_provider AshAuthentication.BcryptProvider

        resettable do
          sender OpsCenter.Accounts.User.Senders.SendPasswordResetEmail
          # these configurations will be the default in a future release
          password_reset_action_name :reset_password_with_token
          request_password_reset_action_name :request_password_reset_token
        end
      end

      remember_me :remember_me

      magic_link do
        identity_field :email
        # Signup disabled: magic links only sign in existing users, they never
        # create accounts. New operators come from the admin panel (/users).
        registration_enabled? false
        require_interaction? true

        sender OpsCenter.Accounts.User.Senders.SendMagicLinkEmail
      end

      api_key do
        api_key_relationship :valid_api_keys
      end
    end
  end

  postgres do
    table "users"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list_users, action: :read
    define :get_by_id, action: :read, get_by: [:id]
    define :set_role, args: [:platform_role]
    define :set_db_query_group, args: [:db_query_group]
    define :approve_user
    define :reject_user
    define :deactivate
    define :enable_totp, args: [:totp_secret]
    define :disable_totp
    define :set_agent_principal, args: [:agent_principal]
    define :invite, args: [:email]
    define :resend_invitation
  end

  actions do
    defaults [:read]

    # B-5405: an admin invites an operator. No password is stored: the
    # operator chooses one through the link in the invitation mail, which is
    # a password reset token. Until then nothing can sign in to the account.
    create :invite do
      description "Create an operator account and mail an invitation to choose a password."
      accept []

      argument :email, :ci_string do
        allow_nil? false
      end

      change set_attribute(:email, arg(:email))
      change SendInvitation
    end

    # B-5405: only while the address is unconfirmed, which is the case until
    # the operator has used an invitation or reset link.
    update :resend_invitation do
      description "Mail a new invitation to an operator who has not chosen a password yet."
      accept []
      require_atomic? false

      validate absent(:confirmed_at), message: "has already accepted an invitation"
      # B-5399: an account with a password (a seeded first admin, for
      # example) is not waiting for an invitation, confirmed or not.
      validate absent(:hashed_password), message: "has already chosen a password"

      change SendInvitation
    end

    update :set_role do
      accept []
      # B-1063: kept non-atomic. The SyncXmppUser after_action that required it is
      # gone with the XMPP off-boarding, but `require_atomic? false` is the safe
      # side of this switch and flipping it is a behaviour change unrelated to
      # removing a chat bus.
      require_atomic? false

      argument :platform_role, :atom,
        allow_nil?: false,
        constraints: [one_of: [:admin, :user, :mission_user]]

      change set_attribute(:platform_role, arg(:platform_role))

      # B-5399: after the change, so it sees the new role.
      validate KeepsAnAdmin
    end

    update :approve_user do
      accept []
      require_atomic? false
      change set_attribute(:status, :active)
    end

    # B-2831 (H9-P1): host-admin membership for the SSH backup path. The
    # github_username is what the Ansible host_admins role provisions from
    # (github.com/<username>.keys); clearing ssh_host_admin (or the username)
    # removes the account/keys on the next play.
    update :set_host_admin do
      accept [:github_username, :ssh_host_admin]
      require_atomic? false

      # A host admin without a GitHub identity has nothing to provision from.
      change fn changeset, _ ->
        if changeset.attributes[:ssh_host_admin] == true and
             is_nil(Ash.Changeset.get_attribute(changeset, :github_username)) do
          Ash.Changeset.add_error(changeset,
            field: :github_username,
            message: "a host admin needs a github_username to provision from"
          )
        else
          changeset
        end
      end
    end

    # B-4845: marks the (deliberately non-admin) account an agent runs as. Only
    # an agent principal or an admin may author and dispatch action proposals.
    update :set_agent_principal do
      accept [:agent_principal]
    end

    update :reject_user do
      accept []
      require_atomic? false
      change set_attribute(:status, :rejected)

      # B-1458 (SEC-07): credentials must not outlive account rejection.
      # The user's API keys are revoked and their API sockets closed
      # (B-3023); the API/MCP pipelines also enforce status == :active at
      # request time (RequireApiAuth). B-5399: session tokens and OAuth
      # refresh tokens go the same way.
      change RevokeAccess
    end

    # B-5399: an admin takes an active account out of use. Nothing is
    # deleted: `approve_user` makes it active again (revoked API keys stay
    # revoked). Every credential is revoked here, and every way in checks the
    # status as well.
    update :deactivate do
      description "Deactivate a user: ends their sessions, API keys and sign-in."
      accept []
      require_atomic? false

      validate NotSelf

      change set_attribute(:status, :deactivated)
      # After the change, so it sees the new status.
      validate KeepsAnAdmin

      change RevokeAccess
    end

    # B-531: confine this user's read-only DB-query (run_project_query) access to a
    # single mission group. nil = unconfined (falls back to the default admin/member
    # rule). Affects ONLY the DB-query tool, not any other access. Admin-only (policy).
    update :set_db_query_group do
      accept []

      argument :db_query_group, :string, allow_nil?: true

      change set_attribute(:db_query_group, arg(:db_query_group))
    end

    update :enable_totp do
      accept []
      argument :totp_secret, :binary, allow_nil?: false, sensitive?: true
      change set_attribute(:totp_secret, arg(:totp_secret))
      change set_attribute(:totp_enabled, true)
    end

    update :disable_totp do
      accept []
      change set_attribute(:totp_secret, nil)
      change set_attribute(:totp_enabled, false)
    end

    read :get_by_subject do
      description "Get a user by the subject claim in a JWT"
      argument :subject, :string, allow_nil?: false
      get? true
      prepare AshAuthentication.Preparations.FilterBySubject
    end

    update :change_password do
      # Use this action to allow users to change their password by providing
      # their current password and a new password.

      require_atomic? false
      accept []
      argument :current_password, :string, sensitive?: true, allow_nil?: false

      argument :password, :string,
        sensitive?: true,
        allow_nil?: false,
        constraints: [min_length: 8]

      argument :password_confirmation, :string, sensitive?: true, allow_nil?: false

      validate confirm(:password, :password_confirmation)

      validate {AshAuthentication.Strategy.Password.PasswordValidation,
                strategy_name: :password, password_argument: :current_password}

      change {HashPasswordChange, strategy_name: :password}
    end

    read :sign_in_with_password do
      description "Attempt to sign in using a email and password."
      get? true

      argument :email, :ci_string do
        description "The email to use for retrieving the user."
        allow_nil? false
      end

      argument :password, :string do
        description "The password to check for the matching user."
        allow_nil? false
        sensitive? true
      end

      # validates the provided email and password and generates a token
      prepare AshAuthentication.Strategy.Password.SignInPreparation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end
    end

    read :sign_in_with_token do
      # In the generated sign in components, we validate the
      # email and password directly in the LiveView
      # and generate a short-lived token that can be used to sign in over
      # a standard controller action, exchanging it for a standard token.
      # This action performs that exchange. If you do not use the generated
      # liveviews, you may remove this action, and set
      # `sign_in_tokens_enabled? false` in the password strategy.

      description "Attempt to sign in using a short-lived sign in token."
      get? true

      argument :token, :string do
        description "The short-lived sign in token."
        allow_nil? false
        sensitive? true
      end

      # validates the provided sign in token and generates a token
      prepare AshAuthentication.Strategy.Password.SignInWithTokenPreparation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end
    end

    create :register_with_password do
      description "Register a new user with a email and password."

      argument :email, :ci_string do
        allow_nil? false
      end

      argument :password, :string do
        description "The proposed password for the user, in plain text."
        allow_nil? false
        constraints min_length: 8
        sensitive? true
      end

      argument :password_confirmation, :string do
        description "The proposed password for the user (again), in plain text."
        allow_nil? false
        sensitive? true
      end

      # Sets the email from the argument
      change set_attribute(:email, arg(:email))

      # Hashes the provided password
      change HashPasswordChange

      # Generates an authentication token for the user
      change AshAuthentication.GenerateTokenChange

      # validates that the password matches the confirmation
      validate PasswordConfirmationValidation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end
    end

    action :request_password_reset_token do
      description "Send password reset instructions to a user if they exist."

      argument :email, :ci_string do
        allow_nil? false
      end

      # creates a reset token and invokes the relevant senders
      run {AshAuthentication.Strategy.Password.RequestPasswordReset, action: :get_by_email}
    end

    read :get_by_email do
      description "Looks up a user by their email"
      get_by :email
    end

    update :reset_password_with_token do
      argument :reset_token, :string do
        allow_nil? false
        sensitive? true
      end

      argument :password, :string do
        description "The proposed password for the user, in plain text."
        allow_nil? false
        constraints min_length: 8
        sensitive? true
      end

      argument :password_confirmation, :string do
        description "The proposed password for the user (again), in plain text."
        allow_nil? false
        sensitive? true
      end

      # validates the provided reset token
      validate AshAuthentication.Strategy.Password.ResetTokenValidation

      # B-5399: a deactivated account gets no new password.
      validate attribute_does_not_equal(:status, :deactivated),
        message: "this account is deactivated"

      # validates that the password matches the confirmation
      validate PasswordConfirmationValidation

      # Hashes the provided password
      change HashPasswordChange

      # Generates an authentication token for the user
      change AshAuthentication.GenerateTokenChange
    end

    read :sign_in_with_magic_link do
      description "Sign in a user with magic link."

      argument :token, :string do
        description "The token from the magic link that was sent to the user"
        allow_nil? false
      end

      # Uses the information from the token to sign in the existing user
      prepare AshAuthentication.Strategy.MagicLink.SignInPreparation

      metadata :token, :string do
        allow_nil? false
      end
    end

    read :sign_in_with_api_key do
      argument :api_key, :string, allow_nil?: false, sensitive?: true
      prepare AshAuthentication.Strategy.ApiKey.SignInPreparation
    end

    action :request_magic_link do
      argument :email, :ci_string do
        allow_nil? false
      end

      run AshAuthentication.Strategy.MagicLink.Request
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if OpsCenter.Access.Checks.FleetOperator
      # Mission users can read themselves
      authorize_if expr(id == ^actor(:id))
    end

    policy action(:set_role) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    # B-2831 (H9-P1): host-admin membership (and the GitHub identity the
    # host_admins role provisions from) is admin-editable only.
    policy action(:set_host_admin) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action(:set_agent_principal) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action(:set_db_query_group) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action([:approve_user, :reject_user, :deactivate]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action([:invite, :resend_invitation]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action([:enable_totp, :disable_totp]) do
      # Users can manage their own TOTP
      authorize_if expr(id == ^actor(:id))
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :email, :ci_string do
      allow_nil? false
      public? true
    end

    attribute :hashed_password, :string do
      sensitive? true
    end

    attribute :confirmed_at, :utc_datetime_usec

    attribute :platform_role, :atom do
      constraints one_of: [:admin, :user, :mission_user]
      default :user
      allow_nil? false
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:active, :pending, :rejected, :deactivated]
      default :pending
      allow_nil? false
      public? true
    end

    # B-2831 (H9-P1): the user's GitHub login — the host_admins Ansible role
    # installs their github.com/<username>.keys on core hosts. Sourced from
    # ops_center so off-boarding here removes host access. nil = no GitHub
    # identity on file (cannot be a host admin).
    attribute :github_username, :string do
      allow_nil? true
      public? true
    end

    # B-2831 (H9-P1): ops_center is the SOURCE OF TRUTH for host-admin
    # membership. Active users with this flag AND a github_username appear in
    # GET /api/internal/host-admins, which the Ansible host_admins role
    # consumes to provision named accounts + keys on every core host.
    # Human SSH is the BACKUP path (B-2721 design); agents use the short-lived
    # ops-agent cert channel instead.
    attribute :ssh_host_admin, :boolean do
      default false
      allow_nil? false
      public? true
    end

    # B-4845: an agent's MCP identity. Grants reach to the proposal
    # create/dispatch actions without platform admin; set via
    # :set_agent_principal by an admin.
    attribute :agent_principal, :boolean do
      default false
      allow_nil? false
      public? true
    end

    # B-531: confines this user's run_project_query access to a single mission
    # group (matched against Project.mission_group). nil = unconfined. Read only by
    # the ProjectQuery DB-query gate — it does not affect any other access.
    attribute :db_query_group, :string do
      allow_nil? true
      public? true

      description "Mission group this user's read-only DB queries are confined to (nil = unconfined)."
    end

    attribute :totp_secret, :binary do
      sensitive? true
    end

    attribute :totp_enabled, :boolean do
      default false
      allow_nil? false
      public? true
    end

    timestamps()
  end

  relationships do
    has_many :backup_codes, OpsCenter.Accounts.BackupCode
    has_many :auth_events, OpsCenter.Accounts.AuthEvent
    has_many :memberships, OpsCenter.Domain.ProjectMembership

    has_many :valid_api_keys, ApiKey do
      filter expr(valid)
    end
  end

  identities do
    identity :unique_email, [:email]
  end
end
