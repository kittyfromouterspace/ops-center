defmodule OpsCenter.Insight.Situation do
  @moduledoc """
  B-2480: one correlated problem — a group of open alerts the correlator
  linked, with the evidence edges that linked them (`OpsCenter.Insight.Correlator`).

  Written only by `OpsCenter.Insight.CorrelateJob`, keyed on the correlator's
  stable `key` so the same problem is one row across ticks. Lifecycle:

    * `:open` — produced by the latest correlation run;
    * `:investigating` — an operator/agent is on it (set by hand, kept by the writer);
    * `:resolved` — the latest run no longer produces it (every member closed);
    * `:dismissed` — an operator said it is not a problem; the writer keeps
      refreshing its members but never reopens it.

  Read-only output (shadow): nothing reads a situation to decide severity,
  notification, routing or approval.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @statuses [:open, :investigating, :resolved, :dismissed]
  @refresh_fields [
    :title,
    :rule,
    :rules,
    :members,
    :member_count,
    :root_entities,
    :evidence,
    :entities,
    :projects,
    :blast_radius,
    :correlator_version,
    :first_seen_at,
    :last_seen_at,
    :score,
    :band,
    :scorer_version,
    :factors,
    :ownership,
    :ownership_evidence
  ]

  def statuses, do: @statuses
  def refresh_fields, do: @refresh_fields

  postgres do
    table "situations"
    repo OpsCenter.Repo

    custom_indexes do
      index [:status, :last_seen_at]
    end
  end

  code_interface do
    define :create
    define :refresh
    define :record_verdict
    define :resolve
    define :open
    define :ranked
    define :get_situation, args: [:id]
    define :by_key, action: :read, get_by: [:key]
  end

  actions do
    defaults [:read]

    create :create do
      accept [:key, :status, :disposition, :shadow_disposition | @refresh_fields]
    end

    update :refresh do
      require_atomic? false
      accept [:status | @refresh_fields]
    end

    # B-2482: set by `Insight.Dispositions.record/2` only. A live verdict sets
    # `disposition` and moves the status; a shadow verdict sets only
    # `shadow_disposition`, so the agent's shadow run never changes what a
    # human sees as decided.
    update :record_verdict do
      require_atomic? false
      accept [:status, :disposition, :shadow_disposition]
    end

    update :resolve do
      require_atomic? false
      change set_attribute(:status, :resolved)
      change set_attribute(:resolved_at, &DateTime.utc_now/0)
    end

    read :open do
      filter expr(status in [:open, :investigating])
      prepare build(sort: [score: :desc_nils_last, blast_radius: :desc, last_seen_at: :desc])
    end

    # B-2481: the MCP `situations` tool. Same set as `:open`, most important
    # first; flat filter/limit/sort from AshAi apply on top.
    read :ranked do
      filter expr(status in [:open, :investigating])
      prepare build(sort: [score: :desc_nils_last, last_seen_at: :desc])
    end

    action :get_situation, :map do
      description """
      One situation with its evidence bundle: the row, `members` as signal rows \
      (cite these ids), `evidence_edges`, the score `factors`, the graph \
      `neighbourhood` of its root entities, and `recent_changes` (change signals \
      in the last 24 h on the root entities or their neighbourhood).
      """

      argument :id, :uuid, allow_nil?: false

      run fn input, _context -> OpsCenter.Insight.Queries.get_situation(input.arguments.id) end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if actor_attribute_equals(:platform_role, :user)
    end

    policy action_type(:action) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if actor_attribute_equals(:platform_role, :user)
    end

    policy action_type([:create, :update]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    # `<rule>:<root entity refs>` — stable across correlation runs.
    attribute :key, :string, allow_nil?: false, public?: true

    attribute :status, :atom do
      allow_nil? false
      default :open
      public? true
      constraints one_of: @statuses
    end

    attribute :title, :string, public?: true
    # The primary rule (host_fanout > same_advisory > single); `rules` is every
    # rule with an evidence edge in this situation.
    attribute :rule, :string, allow_nil?: false, default: "single", public?: true
    attribute :rules, {:array, :string}, allow_nil?: false, default: [], public?: true
    # Member alert refs, `alerts:<id>` — the `source_ref` of their signals.
    attribute :members, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :member_count, :integer, allow_nil?: false, default: 0, public?: true
    # Root-cause candidates as entity refs (`server:a compute host`, `advisory:…`).
    attribute :root_entities, {:array, :string}, allow_nil?: false, default: [], public?: true
    # `[%{"rule", "from", "to", "numbers"}]`, from/to as `alerts:<id>` — what
    # makes the grouping explainable.
    attribute :evidence, {:array, :map}, allow_nil?: false, default: [], public?: true
    attribute :entities, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :projects, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :blast_radius, :integer, allow_nil?: false, default: 0, public?: true
    attribute :correlator_version, :integer, allow_nil?: false, default: 1, public?: true
    attribute :first_seen_at, :utc_datetime_usec, public?: true
    attribute :last_seen_at, :utc_datetime_usec, public?: true
    attribute :resolved_at, :utc_datetime_usec, public?: true
    # B-2481 scorer output; nil until the first scored run.
    attribute :score, :integer, public?: true
    attribute :band, :string, public?: true
    attribute :scorer_version, :integer, public?: true
    # `[%{"name", "value", "weight", "contribution"}]` — the score is reproducible
    # from these + `scorer_version`.
    attribute :factors, {:array, :map}, allow_nil?: false, default: [], public?: true

    # B-2493: who is on it — in_flight / stalled / needs_human / acked / unowned
    # (Insight.Ownership), and the claim / proposal / finding ids that decided it.
    attribute :ownership, :string, allow_nil?: false, default: "unowned", public?: true
    attribute :ownership_evidence, :map, allow_nil?: false, default: %{}, public?: true

    # B-2482: the latest LIVE verdict (`record_disposition` mode "live"); nil
    # until one is. The full history is `Insight.SituationDisposition`.
    attribute :disposition, :string, public?: true
    # The latest SHADOW verdict — what the agent would have decided. Kept apart
    # from `disposition` so shadow agreement can be measured against humans.
    attribute :shadow_disposition, :string, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :unique_key, [:key]
  end
end
