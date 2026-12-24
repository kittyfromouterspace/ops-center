defmodule OpsCenter.Domain.Cron do
  @moduledoc """
  B-21: one scheduled job of a project, run by the control plane.

  On each slot of `schedule` (in `timezone`), `OpsCenter.Jobs.CronTick`
  enqueues `OpsCenter.Jobs.CronRunner`, which runs it in one healthy,
  HTTP-serving replica of the project and fails over to the next one only
  when the job provably did not start. Every slot is recorded as a
  `OpsCenter.Domain.CronRun`. Two kinds:

  - `:http` sends `method path` to the replica.
  - `:command` (B-44) asks the replica's host agent to run the declared argv
    in that VM, as the app's own run user (`Fusebox.CronCommand`).

  The trigger secret is a reference, never a value: `secret_env` names one of
  the project's own bindings (e.g. `CRON_SECRET`). The runner resolves it
  server-side and sends it as `Authorization: Bearer <value>`, or raw in
  `auth_header` when that names another header.

  B-42 adds kind `:checkin`: the app schedules and runs the job itself and
  reports each run (`OpsCenter.Crons.Checkin`); the tick never runs it, and
  `grace_s` is how long after a slot a success may arrive before
  `CronCheckinLate` fires. A check-in cron has no `path`.

  A cron's `source` is `:manual` (declared over MCP/UI with `set_cron`) or
  `:file` (B-43: from the app's `.opscenter/cron.yml`, synced by
  `OpsCenter.Crons.FileSync` when the project's desired version changes).
  File-managed crons change only through the repository file; pause, resume
  and run-now stay operator overrides.
  `last_slot_at` is the scheduler's cursor and is written only by the tick.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Domain.Validations.CronKind
  alias OpsCenter.Domain.Validations.CronSpec

  @spec_fields [
    :name,
    :schedule,
    :timezone,
    :kind,
    :method,
    :path,
    :command,
    :secret_env,
    :auth_header,
    :timeout_s,
    :overlap,
    :catch_up,
    :catch_up_window_s,
    :retry,
    :paused,
    :public,
    :grace_s,
    :alert_on_skip
  ]

  @doc "The fields an operator sets (everything but the cursor)."
  def spec_fields, do: @spec_fields

  postgres do
    table "crons"
    repo OpsCenter.Repo

    references do
      reference :project, on_delete: :delete
    end
  end

  code_interface do
    define :upsert, action: :upsert
    define :for_project, action: :for_project, args: [:project_id]
    define :advance, action: :advance, args: [:last_slot_at]
  end

  actions do
    defaults [:read, :destroy]

    create :upsert do
      primary? true
      # `source` is set on insert only (not an upsert field): an upsert never
      # turns a manual cron into a file-managed one or back.
      accept [:project_id, :source | @spec_fields]
      upsert? true
      upsert_identity :unique_project_name
      upsert_fields @spec_fields -- [:name]
    end

    update :update do
      primary? true
      # The spec validation reads the changeset (schedule + time zone together).
      require_atomic? false
      accept @spec_fields -- [:name]
    end

    # Scheduler bookkeeping: the newest slot the tick has acted on.
    update :advance do
      require_atomic? false
      accept [:last_slot_at]
    end

    read :for_project do
      argument :project_id, :uuid, allow_nil?: false
      filter expr(project_id == ^arg(:project_id))
      prepare build(sort: [name: :asc])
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
    validate {CronKind, []}
    validate {CronSpec, []}, where: [changing(:schedule)]
    validate {CronSpec, []}, where: [changing(:timezone)]

    validate match(:name, ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/) do
      message "lowercase letters, digits, '-' and '_', at most 63 characters"
    end

    validate present(:path),
      where: [attribute_equals(:kind, :http)],
      message: "an http cron needs a path"

    validate match(:path, ~r/\A\/[A-Za-z0-9\/._~%!$&'()*+,;=:@-]*(\?[^\s#]*)?\z/) do
      where present(:path)
      message "an absolute path on the app (starts with /, no scheme, host or spaces)"
    end

    validate match(:secret_env, ~r/\A[A-Z][A-Z0-9_]{0,63}\z/) do
      where present(:secret_env)
      message "the env var name of one of the project's bindings, e.g. CRON_SECRET"
    end

    validate match(:auth_header, ~r/\A[A-Za-z0-9-]{1,64}\z/) do
      message "an HTTP header name"
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      description "Unique within the project, e.g. cleanup-pending-reservations."
    end

    attribute :schedule, :string do
      allow_nil? false
      public? true
      description "Five-field cron expression or @hourly/@daily/…; evaluated in `timezone`."
    end

    attribute :timezone, :string do
      allow_nil? false
      public? true
      default "Etc/UTC"
      description "IANA time zone the schedule is read in, e.g. Europe/Rome."
    end

    attribute :kind, :atom do
      allow_nil? false
      public? true
      default :http
      constraints one_of: [:http, :checkin, :command]

      description ":http — the control plane calls `path` on a replica; :checkin — the app runs the job and reports each run (B-42); :command — the replica's host agent runs a declared argv in the VM (B-44)."
    end

    attribute :method, :atom do
      allow_nil? false
      public? true
      default :post
      constraints one_of: [:get, :post]
    end

    attribute :path, :string do
      allow_nil? true
      public? true

      description "Path on the app, e.g. /api/cron/cleanup. Required for :http, none for :checkin or :command."
    end

    attribute :command, {:array, :string} do
      allow_nil? true
      public? true

      description ~s(Kind :command: the argv to run in the VM, e.g. ["php", "artisan", "schedule:run"]. Never a shell string.)
    end

    attribute :secret_env, :string do
      allow_nil? true
      public? true

      description "Env var name of the project binding whose value is the trigger secret (never the value)."
    end

    attribute :auth_header, :string do
      allow_nil? false
      public? true
      default "authorization"

      description "Header carrying the secret: `authorization` sends `Bearer <value>`, any other sends the raw value."
    end

    attribute :timeout_s, :integer do
      allow_nil? false
      public? true
      default 60
      constraints min: 1, max: 3600
    end

    attribute :overlap, :atom do
      allow_nil? false
      public? true
      default :skip
      constraints one_of: [:skip, :allow]
      description ":skip records a slot as skipped while the previous run still executes."
    end

    attribute :catch_up, :atom do
      allow_nil? false
      public? true
      default :none
      constraints one_of: [:none, :latest]

      description "After an outage: :none records the missed slot, :latest runs the newest one inside the window."
    end

    attribute :catch_up_window_s, :integer do
      allow_nil? false
      public? true
      default 3600
      constraints min: 60, max: 604_800
    end

    attribute :retry, :boolean do
      allow_nil? false
      public? true
      default false
      description "Retry a failed run (up to 3 attempts). Only for idempotent jobs."
    end

    attribute :paused, :boolean do
      allow_nil? false
      public? true
      default false
    end

    attribute :public, :boolean do
      allow_nil? false
      public? true
      default false
      description "false (default): the public edge refuses this path from outside."
    end

    attribute :source, :atom do
      allow_nil? false
      public? true
      default :manual
      constraints one_of: [:manual, :file]

      description ":manual (MCP/UI) or :file (the app's .opscenter/cron.yml, B-43)."
    end

    attribute :grace_s, :integer do
      allow_nil? false
      public? true
      default 900
      constraints min: 60, max: 86_400

      description ":checkin only: how long after a slot a success check-in may arrive before CronCheckinLate."
    end

    attribute :alert_on_skip, :boolean do
      allow_nil? false
      public? true
      default true

      description "false: a slot skipped on purpose (skipped_missed, skipped_overlap) raises no alert. " <>
                    "A stopped scheduler or a stuck run still alerts."
    end

    attribute :last_slot_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "Scheduler cursor: the newest slot the tick acted on."
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    has_many :runs, OpsCenter.Domain.CronRun
  end

  identities do
    identity :unique_project_name, [:project_id, :name]
  end
end
