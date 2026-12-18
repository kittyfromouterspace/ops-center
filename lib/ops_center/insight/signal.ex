defmodule OpsCenter.Insight.Signal do
  @moduledoc """
  B-2479 (agentic-soc P0): one row per OBSERVATION, append-only.

  The raw observations ops_center makes are spread over tables that each
  overwrite their own history: `alerts` keeps one row per identity and rewrites
  it every episode, `log_findings` resolves in place, `host_facts` is current
  state only. None of them can answer "what happened to entity X, and what
  changed just before". A signal is the immutable fact that something was
  observed, tagged with the entities it is about, so the correlator (B-2480)
  and the scorer (B-2481) can work over one timeline.

  ## Shape

    * `kind` — what was observed (see `@kinds`).
    * `source_ref` — the row that produced it, `"<table>:<id>"`, so a signal can
      always be traced back to its evidence.
    * `entities` — typed refs, `"<type>:<name>"`: `project:blog`,
      `server:a compute host`, `package:ash@3.37.1`, `advisory:GHSA-…`,
      `rule:error_rate_spike`. Entity refs are what correlation joins on.
    * `facts` — numbers and enums, never prose. The message text stays on the
      source row; a signal carries what code can compare.
    * `observed_at` — when the observation was made (not when it was written).

  Written only by `OpsCenter.Insight.Signals.emit/1`, which never raises, so an
  emitter can sit on a hot path (Monitoring.dispatch) without being able to
  break it. Retention: 90 days (`Jobs.PruneReconcilerDecisions`).

  Shadow-only by construction: nothing reads signals to decide severity,
  notification, routing or approval.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @kinds [
    :alert_fired,
    :alert_resolved,
    :log_finding,
    :health_transition,
    :change,
    :host_fact_delta,
    :advisory,
    :metric_anomaly,
    # B-2483: a shape of log line we have never seen (`new`), or a rare shape
    # bursting (`rare_burst`) — the Drain miner's output (Insight.LogTemplates).
    :log_template,
    # B-2484: runtime security evidence on the same pipeline — Falco rule hits
    # (kind :security, one per event; the SecurityBurst rule groups them) and
    # sshd `Accepted publickey` operator access (kind :access, source IP +
    # fingerprint — the benign_change hint's input).
    :security,
    :access
  ]

  def kinds, do: @kinds

  postgres do
    table "signals"
    repo OpsCenter.Repo

    custom_indexes do
      index [:observed_at]
      index [:kind, :observed_at]
      index [:entities], using: "gin"
    end
  end

  code_interface do
    define :create
    define :recent, args: [:since]
    define :for_entity, args: [:entity, :since]
    define :entity_timeline, args: [:entity, :since]
  end

  actions do
    defaults [:read]

    create :create do
      accept [:kind, :source_ref, :entities, :facts, :observed_at]
    end

    read :recent do
      argument :since, :utc_datetime_usec, allow_nil?: false

      argument :kind, :atom do
        constraints one_of: @kinds
      end

      filter expr(observed_at >= ^arg(:since))
      filter expr(is_nil(^arg(:kind)) or kind == ^arg(:kind))
      prepare build(sort: [observed_at: :desc])
    end

    read :for_entity do
      argument :entity, :string, allow_nil?: false
      argument :since, :utc_datetime_usec, allow_nil?: false

      # Array containment (`@>`) so the GIN index on `entities` can serve it;
      # `= ANY(...)` would not use it.
      filter expr(
               fragment("? @> ARRAY[?]::text[]", entities, ^arg(:entity)) and
                 observed_at >= ^arg(:since)
             )

      prepare build(sort: [observed_at: :desc])
    end

    # B-2481: the MCP `entity_timeline` tool.
    action :entity_timeline, {:array, :map} do
      description """
      Every signal about one entity, newest first (at most 200): alert openings and \
      closings, log findings, changes. `entity` is a typed ref — `project:blog`, \
      `server:a compute host`, `package:ash@3.37.1`, `advisory:EEF-CVE-…`. `since` defaults \
      to 7 days ago.
      """

      argument :entity, :string, allow_nil?: false
      argument :since, :utc_datetime_usec

      run fn input, _context ->
        OpsCenter.Insight.Queries.entity_timeline(input.arguments.entity, input.arguments[:since])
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
      authorize_if actor_attribute_equals(:platform_role, :user)
    end

    policy action_type(:action) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if actor_attribute_equals(:platform_role, :user)
    end

    policy action_type(:create) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: @kinds
    end

    attribute :source_ref, :string do
      allow_nil? true
      public? true
    end

    attribute :entities, {:array, :string} do
      allow_nil? false
      default []
      public? true
    end

    attribute :facts, :map do
      allow_nil? false
      default %{}
      public? true
    end

    attribute :observed_at, :utc_datetime_usec do
      allow_nil? false
      default &DateTime.utc_now/0
      public? true
    end

    create_timestamp :inserted_at
  end
end
