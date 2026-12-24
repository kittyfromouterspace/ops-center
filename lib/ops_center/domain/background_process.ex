defmodule OpsCenter.Domain.BackgroundProcess do
  @moduledoc """
  B-46: one declared background process of a project (a queue worker, Horizon,
  a websocket server, any stack's long-running worker), modelled on Laravel
  Forge's background-process form.

  The control plane gives each serving replica the spec for its VM
  (`OpsCenter.BackgroundProcesses.Sync`); the host agent installs it and the
  guest supervisor (`procsup`) runs `argv` `processes` times, restarting it,
  counting failures and stopping it gracefully with `stop_signal` and
  `stop_seconds`. See docs/background-processes.md.

  `argv` is a list, never a shell string. `replicas: :one` runs the process on
  exactly one replica fleet-wide: `assigned_server` is chosen and moved by the
  control plane only, never set by an operator. `gen` is bumped by
  `restart_process`; a changed `gen` makes the supervisor restart the
  instances gracefully.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @spec_fields [
    :name,
    :argv,
    :run_user,
    :working_dir,
    :processes,
    :replicas,
    :start_seconds,
    :stop_seconds,
    :stop_signal,
    :paused
  ]

  @doc "The fields an operator sets."
  def spec_fields, do: @spec_fields

  postgres do
    table "background_processes"
    repo OpsCenter.Repo

    references do
      reference :project, on_delete: :delete
    end
  end

  code_interface do
    define :upsert, action: :upsert
    define :for_project, action: :for_project, args: [:project_id]
    define :all_active, action: :all_active
  end

  actions do
    defaults [:read, :destroy]

    create :upsert do
      primary? true
      accept [:project_id | @spec_fields]
      upsert? true
      upsert_identity :unique_project_name
      upsert_fields @spec_fields -- [:name]
    end

    update :update do
      primary? true
      require_atomic? false
      accept @spec_fields -- [:name]
    end

    # Control plane only: where a `replicas: :one` process runs.
    update :assign do
      require_atomic? false
      accept [:assigned_server]
    end

    update :bump_gen do
      require_atomic? false
      change atomic_update(:gen, expr(gen + 1))
    end

    read :for_project do
      argument :project_id, :uuid, allow_nil?: false
      filter expr(project_id == ^arg(:project_id))
      prepare build(sort: [name: :asc])
    end

    read :all_active do
      prepare build(sort: [project_id: :asc, name: :asc])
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

  validations do
    validate match(:name, ~r/\A[a-z0-9][a-z0-9_-]{0,39}\z/) do
      message "lowercase letters, digits, '-' and '_', at most 40 characters"
    end

    validate {OpsCenter.Domain.Validations.ProcessSpec, []}
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      description "Unique within the project, e.g. queue-default or horizon."
    end

    attribute :argv, {:array, :string} do
      allow_nil? false
      public? true

      description ~s(The command as a list, e.g. ["php", "artisan", "horizon"]. Never a shell string.)
    end

    attribute :run_user, :string do
      allow_nil? true
      public? true
      description "User to run as; nil = the app's user. root is refused."
    end

    attribute :working_dir, :string do
      allow_nil? false
      public? true
      default "/opt/app"
    end

    attribute :processes, :integer do
      allow_nil? false
      public? true
      default 1
      constraints min: 1, max: 16
      description "Instances per replica."
    end

    attribute :replicas, :atom do
      allow_nil? false
      public? true
      default :all
      constraints one_of: [:all, :one]
      description ":all runs on every replica; :one on exactly one replica fleet-wide."
    end

    attribute :start_seconds, :integer do
      allow_nil? false
      public? true
      default 1
      constraints min: 0, max: 300
      description "Minimum runtime for a start to count as successful."
    end

    attribute :stop_seconds, :integer do
      allow_nil? false
      public? true
      default 30
      constraints min: 1, max: 3600
      description "Grace after stop_signal before SIGKILL; must exceed the longest job."
    end

    attribute :stop_signal, :atom do
      allow_nil? false
      public? true
      default :TERM
      constraints one_of: [:TERM, :INT, :QUIT, :HUP, :USR1, :USR2]
    end

    attribute :paused, :boolean do
      allow_nil? false
      public? true
      default false
    end

    attribute :assigned_server, :string do
      allow_nil? true
      public? true
      description "replicas: :one only — the server it runs on; managed by the control plane."
    end

    attribute :gen, :integer do
      allow_nil? false
      public? true
      default 0
      description "Restart generation; restart_process bumps it."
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
    identity :unique_project_name, [:project_id, :name]
  end
end
