defmodule OpsCenter.Domain.BackgroundProcessState do
  @moduledoc """
  B-46: the latest observed state of one declared background process on one
  server, written by `OpsCenter.BackgroundProcesses.Sync` from the host
  agent's reading of the guest supervisor (one row per project, server and
  process; overwritten each sync).

  `supervisor` is `:up`, `:down` (the VM runs but its supervisor does not) or
  `:unreachable` (the host agent or the VM could not be asked). `reported_at`
  is when the state was last read successfully, so an alert can tell stale
  from fresh.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @fields [
    :project_id,
    :server_name,
    :process_name,
    :vm_name,
    :supervisor,
    :desired,
    :running,
    :restarts,
    :failed,
    :last_exit,
    :last_exit_at,
    :flapping,
    :spec_hash,
    :reported_at,
    :degraded_since,
    :error
  ]

  postgres do
    table "background_process_states"
    repo OpsCenter.Repo

    references do
      reference :project, on_delete: :delete
    end
  end

  code_interface do
    define :record, action: :record
    define :for_project, action: :for_project, args: [:project_id]
    define :all_states, action: :all_states
  end

  actions do
    defaults [:read, :destroy]

    create :record do
      accept @fields
      upsert? true
      upsert_identity :unique_server_process
      upsert_fields @fields -- [:project_id, :server_name, :process_name]
    end

    read :for_project do
      argument :project_id, :uuid, allow_nil?: false
      filter expr(project_id == ^arg(:project_id))
      prepare build(sort: [process_name: :asc, server_name: :asc])
    end

    read :all_states do
      prepare build(sort: [project_id: :asc, process_name: :asc, server_name: :asc])
    end
  end

  policies do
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

    attribute :server_name, :string, allow_nil?: false, public?: true
    attribute :process_name, :string, allow_nil?: false, public?: true
    attribute :vm_name, :string, public?: true

    attribute :supervisor, :atom do
      allow_nil? false
      public? true
      default :unreachable
      constraints one_of: [:up, :down, :unreachable]
    end

    attribute :desired, :integer, allow_nil?: false, default: 0, public?: true
    attribute :running, :integer, allow_nil?: false, default: 0, public?: true
    attribute :restarts, :integer, allow_nil?: false, default: 0, public?: true
    attribute :failed, :integer, allow_nil?: false, default: 0, public?: true
    attribute :last_exit, :integer, public?: true
    attribute :last_exit_at, :utc_datetime_usec, public?: true
    attribute :flapping, :boolean, allow_nil?: false, default: false, public?: true
    attribute :spec_hash, :string, public?: true
    attribute :reported_at, :utc_datetime_usec, public?: true

    attribute :degraded_since, :utc_datetime_usec do
      public? true

      description "Since when fewer instances run than declared, or the state cannot be read; nil when healthy."
    end

    attribute :error, :string do
      public? true
      description "Why the last read or apply failed (bounded), nil when fine."
    end

    timestamps()
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_server_process, [:project_id, :server_name, :process_name]
  end
end
