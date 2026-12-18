defmodule OpsCenter.Domain.ConvergerDivergence do
  @moduledoc """
  What each Converger (§2.12) currently sees as diverged — the `/drift` surface
  the manifest requires *before* a converger is allowed to act (§1.6).

  ## Why this exists

  `Converger.Runner` emits `[:ops_center, :converger, :divergence]` telemetry on
  every tick, and until now **nothing consumed it**. Eight convergers were
  registered, five of them in `:shadow`, all emitting into the void. That makes
  the manifest's shadow-first discipline unobservable in practice: a shadow soak
  you cannot read is indistinguishable from a converger that is silently inert —
  the exact confusion B-768 hit, where a Forbidden read made a converger observe
  nothing while looking, from outside, like a healthy one with nothing to report.

  You cannot graduate what you cannot see. This table is what makes
  "flip it to `:authoritative`" an evidence-based decision.

  ## Current state, NOT an append-only log

  One row per `{converger, divergence_key}` that is diverged RIGHT NOW; the row
  is deleted when the divergence clears. Deliberately not a decision log:
  B-107 recorded `reconciler_decisions` reaching 1.1M rows / 526 MB and taxing
  the Patroni leader on every hot read, and an audit trail that degrades the
  control plane it audits is self-defeating. A current-state table is bounded by
  the number of things actually wrong, which in steady state is zero, and needs
  no pruning job.

  `first_seen_at` is kept precisely so the soak question — "how long has this
  been diverged, and did it ever clear?" — is still answerable without a log.

  ## Single writer (§4 invariant 1)

  Written only by `Converger.Runner`, and only on the LEADER node. Every node
  runs every converger and diagnoses the same underlying truth, so the leader's
  view is COMPLETE — this is not the B-875 trap, where the leader's clock only
  advanced on ticks the leader happened to win. One writer is what lets a tick
  clear rows that are no longer diverged without two nodes fighting over the set.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "converger_divergences"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :for_converger, args: [:converger]
    define :record
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    read :for_converger do
      argument :converger, :string, allow_nil?: false
      filter expr(converger == ^arg(:converger))
    end

    create :record do
      description "Upsert the current state of one divergence. Writer: Converger.Runner (leader only)."
      upsert? true
      upsert_identity :unique_divergence

      accept [:converger, :divergence_key, :node_name, :mode, :summary, :payload, :last_seen_at]

      # `upsert_fields` is doing two distinct jobs, both load-bearing:
      #
      #   1. `first_seen_at` is absent, so it survives the upsert. It is set on
      #      create below and never touched again — which is the whole reason to
      #      keep current state rather than a log ("how long has this been
      #      wrong?" stays answerable).
      #   2. the `converge_*` fields are absent, so the NEXT observation tick
      #      cannot wipe the outcome of the last converge attempt. Those are
      #      written by `:update` from a different code path; listing them here
      #      would blank them every tick and make a converger look like it had
      #      never acted.
      upsert_fields [:node_name, :mode, :summary, :payload, :last_seen_at]

      change set_attribute(:first_seen_at, &DateTime.utc_now/0)
    end

    update :update do
      description "Record a converge outcome. Writer: Converger.Runner (leader only)."
      accept [:converge_attempted_at, :converge_outcome, :converge_error]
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

    attribute :converger, :string do
      allow_nil? false
      public? true
      description "Converger.name/0, e.g. \"placement_orphan\". Writer: Converger.Runner."
    end

    attribute :divergence_key, :string do
      allow_nil? false
      public? true
      description "Stable per-divergence key from Converger.divergence_key/1, inspected."
    end

    attribute :node_name, :string do
      public? true
      description "The node that observed it — the leader, since only the leader records."
    end

    attribute :mode, :atom do
      constraints one_of: [:disabled, :shadow, :authoritative]
      public? true

      description "The converger's mode when this was observed. :shadow means it was surfaced but NOT acted on."
    end

    attribute :summary, :string do
      public? true
      description "Human-readable one-liner for the drift dashboard."
    end

    attribute :payload, :map do
      default %{}
      public? true
      description "The divergence term itself, for detail rendering."
    end

    attribute :first_seen_at, :utc_datetime_usec do
      public? true

      description "When this divergence was FIRST observed and not cleared since. Survives upsert."
    end

    attribute :last_seen_at, :utc_datetime_usec do
      public? true

      description "Most recent tick that still saw it. A stale value means the recorder stopped, not that it cleared."
    end

    attribute :converge_attempted_at, :utc_datetime_usec do
      public? true
    end

    attribute :converge_outcome, :atom do
      constraints one_of: [:ok, :error, :verify_failed, :rate_limited]
      public? true

      description "Outcome of the last converge attempt. nil in :shadow — surfaced, never acted on."
    end

    attribute :converge_error, :string do
      public? true
    end

    timestamps()
  end

  identities do
    identity :unique_divergence, [:converger, :divergence_key]
  end
end
