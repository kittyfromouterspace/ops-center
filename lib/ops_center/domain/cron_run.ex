defmodule OpsCenter.Domain.CronRun do
  @moduledoc """
  B-21: one slot of a `OpsCenter.Domain.Cron`, run or not.

  The identity (cron, slot, trigger) is what makes a slot run at most once: the
  runner starts by inserting this row, and a second job for the same slot (a
  duplicate enqueue across a leader change) finds it and stops. Rows hold
  metadata only; the response body and any output go to the logs.

  Kept 30 days (`OpsCenter.Jobs.CronRunPruner`).
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @statuses [
    :running,
    :succeeded,
    :failed,
    :timeout,
    :no_replica,
    :skipped_overlap,
    :skipped_missed,
    # B-44: a command run stopped because its VM was stopped (a deploy). Final:
    # never retried, never run again on another VM.
    :interrupted
  ]

  def statuses, do: @statuses

  postgres do
    table "cron_runs"
    repo OpsCenter.Repo

    references do
      reference :cron, on_delete: :delete
      reference :project, on_delete: :delete
    end

    custom_indexes do
      index [:cron_id, :started_at]
      index [:started_at]
    end
  end

  code_interface do
    define :start, action: :start
    define :finish, action: :finish
    define :checkin, action: :checkin
    define :for_cron, action: :for_cron, args: [:cron_id]
  end

  actions do
    defaults [:read, :destroy]

    create :start do
      primary? true

      accept [
        :cron_id,
        :project_id,
        :slot_at,
        :trigger,
        :status,
        :started_at,
        :finished_at,
        :duration_ms,
        :attempts,
        :error
      ]
    end

    update :finish do
      primary? true

      accept [
        :status,
        :finished_at,
        :duration_ms,
        :replica,
        :server_name,
        :http_status,
        :exit_code,
        :error,
        :attempts
      ]
    end

    # B-42: a check-in ping (re)opens or closes the slot's row.
    update :checkin do
      accept [:status, :started_at, :finished_at, :duration_ms, :error]
    end

    read :for_cron do
      argument :cron_id, :uuid, allow_nil?: false
      argument :limit, :integer, default: 50
      filter expr(cron_id == ^arg(:cron_id))
      prepare build(sort: [started_at: :desc], limit: arg(:limit))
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

    attribute :slot_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "The scheduled slot (UTC); for a manual run, when it was asked for."
    end

    attribute :trigger, :atom do
      allow_nil? false
      public? true
      default :schedule
      constraints one_of: [:schedule, :catch_up, :manual, :checkin]
    end

    attribute :status, :atom do
      allow_nil? false
      public? true
      default :running
      constraints one_of: @statuses
    end

    attribute :started_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :finished_at, :utc_datetime_usec, public?: true
    attribute :duration_ms, :integer, public?: true

    attribute :replica, :string do
      public? true
      description "The replica address that answered (or was last tried)."
    end

    attribute :server_name, :string, public?: true
    attribute :http_status, :integer, public?: true

    attribute :exit_code, :integer do
      public? true
      description "B-44: the command's exit code (command crons only)."
    end

    attribute :error, :string do
      public? true
      description "Bounded reason, never headers or secrets."
    end

    attribute :attempts, :integer do
      allow_nil? false
      public? true
      default 1
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :cron, OpsCenter.Domain.Cron do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? false
      attribute_writable? true
      public? true
    end
  end

  identities do
    identity :unique_slot, [:cron_id, :slot_at, :trigger]
  end
end
