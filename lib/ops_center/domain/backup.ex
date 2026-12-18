defmodule OpsCenter.Domain.Backup do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "backups"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :create
    define :update
    define :by_status, action: :by_status
    define :recent, action: :recent
    define :mark_completed, action: :mark_completed
    define :mark_failed, action: :mark_failed
  end

  actions do
    defaults [:read, :destroy]

    read :by_status do
      argument :status, :atom, allow_nil?: false
      filter expr(status == ^arg(:status))
    end

    read :recent do
      argument :limit, :integer, default: 50
      prepare build(sort: [started_at: :desc], limit: arg(:limit))
    end

    create :create do
      accept [
        :backup_type,
        :database_name,
        :status,
        :started_at,
        :completed_at,
        :size_bytes,
        :tarsnap_archive,
        :error_message,
        :metadata
      ]
    end

    update :update do
      require_atomic? false

      accept [
        :status,
        :completed_at,
        :size_bytes,
        :tarsnap_archive,
        :error_message,
        :metadata
      ]
    end

    update :mark_completed do
      require_atomic? false
      accept [:size_bytes, :tarsnap_archive]
      change set_attribute(:status, :completed)

      change fn changeset, _context ->
        Ash.Changeset.force_change_attribute(changeset, :completed_at, DateTime.utc_now())
      end
    end

    update :mark_failed do
      require_atomic? false
      accept [:error_message]
      change set_attribute(:status, :failed)

      change fn changeset, _context ->
        Ash.Changeset.force_change_attribute(changeset, :completed_at, DateTime.utc_now())
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if OpsCenter.Access.Checks.FleetOperator
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :backup_type, :atom do
      constraints one_of: [:full, :incremental]
      default :full
      allow_nil? false
      public? true
    end

    attribute :database_name, :string do
      allow_nil? false
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:pending, :in_progress, :completed, :failed]
      default :pending
      allow_nil? false
      public? true
    end

    attribute :started_at, :utc_datetime do
      allow_nil? false
      public? true
    end

    attribute :completed_at, :utc_datetime do
      public? true
    end

    attribute :size_bytes, :integer do
      public? true
    end

    attribute :tarsnap_archive, :string do
      public? true
    end

    attribute :error_message, :string do
      public? true
    end

    attribute :metadata, :map do
      default %{}
      public? true
    end

    timestamps()
  end

  identities do
    identity :unique_tarsnap_archive, [:tarsnap_archive]
  end
end
