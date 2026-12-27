defmodule OpsCenter.Domain.OperatorAction do
  @moduledoc """
  Append-only audit log of operator-dispatched primitives on `/drift`.

  When the reconciler is sick or stuck, admins can dispatch individual
  actuator primitives directly from `/drift` without SSH. Every dispatch
  writes a row here BEFORE invoking the actuator, then updates the row
  with the outcome. Manifest §5.1 #15 + §5.3 amendment.

  ## Writers

  Writers: `OpsCenterWeb.DriftLive` event handlers (admin-only), and
  `OpsCenter.Domain.CronControl` for project cron changes (B-21),
  `OpsCenter.Domain.ProcessControl` (B-46) and FleetControl's
  `set_project_environment` (B-57) and `rename_project` (B-67).
  The reconciler does NOT write to this table.

  ## Why not use ReconcilerDecision rows

  Operator-dispatched actions have different semantics: they are
  intentional overrides, not loop-driven convergence. A separate table
  keeps the audit trail clean and allows different retention policies.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "operator_actions"
    repo OpsCenter.Repo

    references do
      reference :project, on_delete: :nilify
      reference :server, on_delete: :nilify
    end
  end

  code_interface do
    define :list, action: :read
    define :recent, action: :recent

    define :record,
      args: [:action_type, :project_id, :server_id, :target_version, :reason, :actor_id]

    define :update_outcome, args: [:outcome, :outcome_reason]
  end

  actions do
    # B-4852: an append-only audit has no destroy.
    defaults [:read]

    read :recent do
      prepare build(sort: [executed_at: :desc], limit: 100)
    end

    create :record do
      description """
      Record an operator-dispatched primitive. The row is written before
      the actuator is called so the audit trail is complete even if the
      call times out or crashes. The caller updates :outcome afterwards.
      """

      # B-5396: actor_email was an attribute nothing could write; /drift sent
      # it, so every dispatch from that page was refused before it ran.
      accept [
        :action_type,
        :project_id,
        :server_id,
        :target_version,
        :reason,
        :actor_id,
        :actor_email
      ]

      change set_attribute(:executed_at, &DateTime.utc_now/0)
      change set_attribute(:outcome, :pending)
    end

    update :update_outcome do
      description "Record the result of the dispatched primitive."
      accept [:outcome, :outcome_reason]
      require_atomic? false
    end
  end

  # B-4852: the audit is written by the operator UI with authorize?: false;
  # through the API only admins may read or write it.
  policies do
    policy always() do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :action_type, :atom do
      description "Which actuator primitive was dispatched."
      # B-21: project cron changes over MCP/UI (CronControl) are operator
      # overrides too, and the MCP call log keeps argument keys only.
      constraints one_of: [
                    :start_vm,
                    :stop_vm,
                    :abandon_swap,
                    :apply_config,
                    :cron_set,
                    :cron_delete,
                    :cron_pause,
                    :cron_resume,
                    :cron_run_now,
                    # B-46: background processes
                    :process_set,
                    :process_delete,
                    :process_restart,
                    :process_pause,
                    :process_resume,
                    # B-57: a project's environment (and test APP_ENV name)
                    :project_environment_set,
                    # B-19: the coding agent fetched a project's dev secrets
                    :dev_secrets_fetched,
                    # B-67: a project's display name changed (rename_project)
                    :project_renamed
                  ]

      allow_nil? false
      public? true
    end

    attribute :target_version, :string do
      description "Artifact hash used as the action target (start_vm / stop_vm). Nil for abandon_swap / apply_config."
      public? true
    end

    attribute :reason, :string do
      description "Operator-supplied justification for the action, entered in the confirmation modal."
      public? true
    end

    attribute :actor_id, :uuid do
      description "User ID of the admin who dispatched the action. Denormalized for retention (user rows may be deleted)."
      public? true
    end

    attribute :actor_email, :string do
      description "Email of the dispatching admin at the time of dispatch, for human-readable audit."
      public? true
    end

    attribute :outcome, :atom do
      description "Result recorded after actuator invocation."
      constraints one_of: [:pending, :ok, :error]
      default :pending
      allow_nil? false
      public? true
    end

    attribute :outcome_reason, :string do
      description "Inspected error term when outcome = :error, or additional context on :ok."
      public? true
    end

    attribute :executed_at, :utc_datetime_usec do
      description "When the action was dispatched (before actuator call)."
      allow_nil? false
      default &DateTime.utc_now/0
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? true
      public? true
    end

    belongs_to :server, OpsCenter.Domain.Server do
      allow_nil? true
      public? true
    end
  end
end
