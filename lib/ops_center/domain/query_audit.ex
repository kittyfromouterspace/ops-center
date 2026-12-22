defmodule OpsCenter.Domain.QueryAudit do
  @moduledoc """
  Append-only audit of read-only tenant-DB queries (B-529, epic B-525).

  Every `run_project_query` call (B-528) writes one row here — success or
  failure — so there is a traceable record of who read what from which project's
  database (manifest §4 invariant 6, §1.6 visibility). Writes are best-effort:
  `OpsCenter.Domain.ProjectQuery` never lets an audit failure break the query
  path (it logs and moves on).

  ## Writer

  Two writers: the `run_project_query` action and the `lakehouse_query`
  action (B-5133, lakehouse corpus reads against the same audit shape).
  Nothing else writes this table.

  ## Retention

  Pruned on a rolling window by `OpsCenter.Jobs.PruneReconcilerDecisions`
  (the shared audit-retention worker), like `reconciler_decisions`.

  ## Secret hygiene (S1.6)

  `sql_text` is operator-supplied (admin-gated) and stored truncated for the
  audit trail. It is the admin's own input; we do not decrypt or store any tenant
  data values here — only the query text, row count, and timing.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "query_audits"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :recent, action: :recent

    define :record,
      args: [
        :project_slug,
        :sql_text,
        :outcome,
        :row_count,
        :truncated,
        :duration_ms,
        :outcome_reason,
        :actor_id,
        :actor_email
      ]
  end

  actions do
    defaults [:read, :destroy]

    read :recent do
      argument :project_slug, :string, allow_nil?: true
      prepare build(sort: [executed_at: :desc], limit: 100)

      filter expr(is_nil(^arg(:project_slug)) or project_slug == ^arg(:project_slug))
    end

    create :record do
      description "Record one read-only project-DB query. Written best-effort by the run_project_query action."

      accept [
        :project_slug,
        :sql_text,
        :outcome,
        :row_count,
        :truncated,
        :duration_ms,
        :outcome_reason,
        :actor_id,
        :actor_email
      ]

      change set_attribute(:executed_at, &DateTime.utc_now/0)
    end
  end

  policies do
    # Reads are admin-only (the audit may reveal what data was inspected).
    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    # The action writes with authorize?: false; keep create permissive so a
    # system write is never blocked.
    policy action_type(:create) do
      authorize_if always()
    end

    policy action_type(:destroy) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :project_slug, :string do
      description "Slug of the project whose DB was queried."
      allow_nil? false
      public? true
    end

    attribute :sql_text, :string do
      description "The submitted query text (truncated). Operator input, admin-gated; no tenant data values are stored."
      public? true
    end

    attribute :outcome, :atom do
      description "Whether the query succeeded or errored."
      constraints one_of: [:ok, :error]
      allow_nil? false
      public? true
    end

    attribute :row_count, :integer do
      description "Rows returned (after caps). Nil/0 on error."
      public? true
    end

    attribute :truncated, :boolean do
      description "True if the result was capped by the row/byte limit."
      default false
      public? true
    end

    attribute :duration_ms, :integer do
      description "Wall-clock duration of the query in milliseconds."
      public? true
    end

    attribute :outcome_reason, :string do
      description "Error message when outcome = :error; nil on success."
      public? true
    end

    attribute :actor_id, :uuid do
      description "User ID of the querying admin (denormalized — user rows may be deleted)."
      public? true
    end

    attribute :actor_email, :string do
      description "Email of the querying admin at query time, for human-readable audit."
      public? true
    end

    attribute :executed_at, :utc_datetime_usec do
      description "When the query ran."
      allow_nil? false
      default &DateTime.utc_now/0
      public? true
    end

    timestamps()
  end
end
