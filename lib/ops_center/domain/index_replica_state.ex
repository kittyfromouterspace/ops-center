defmodule OpsCenter.Domain.IndexReplicaState do
  @moduledoc """
  Per-node observed state of the Meilisearch search index (B-094 §4 — the
  `/drift` visibility half).

  Since the Phase 2 cutover each node builds and serves its own index from the
  S3 parquet log; divergence between nodes is the drift signal. One row per
  server, upserted on every `MeilisearchSyncCheck` tick (1-minute Oban cron)
  from a direct `:7701` container stats read — observed state, never inferred
  (manifest §1.4).

  Single writer (playbook R9): `OpsCenter.Jobs.MeilisearchSyncCheck` only.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "index_replica_states"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :upsert
  end

  actions do
    defaults [:read, :destroy]

    create :upsert do
      primary? true

      accept [
        :server_name,
        :doc_count,
        :is_indexing,
        :observed_at,
        :meili_role,
        :received_hwm,
        :adopted_hwm,
        :facet_digest
      ]

      upsert? true
      upsert_identity :unique_server

      upsert_fields [
        :doc_count,
        :is_indexing,
        :observed_at,
        :meili_role,
        :received_hwm,
        :adopted_hwm,
        :facet_digest
      ]
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :server_name, :string do
      description "Canonical servers.name. One row per server (unique_server identity)."
      allow_nil? false
      public? true
    end

    attribute :doc_count, :integer do
      description "numberOfDocuments from the node's local :7701 stats. Writer: MeilisearchSyncCheck."
      allow_nil? false
      public? true
    end

    attribute :is_indexing, :boolean do
      description "isIndexing from the node's local :7701 stats (tail actively applying). Writer: MeilisearchSyncCheck."
      default false
      allow_nil? false
      public? true
    end

    attribute :observed_at, :utc_datetime_usec do
      description "When the stats read happened. Writer: MeilisearchSyncCheck."
      allow_nil? false
      public? true
    end

    # --- B-195: ZFS primary/replica topology (additive; nil under the legacy
    # B-094 per-node self-build model until a node is assigned a meili role). ---
    attribute :meili_role, :atom do
      description """
      This server's role in the meili topology. B-454 transport cadence:
      `:build` (the sole sharded indexer, a build host) or `:serving` (receives +
      activates shipped snapshots). Retired B-195 ZFS replication: `:primary` /
      `:replica`. `:standalone` = legacy B-094 per-node self-build. nil = not
      yet assigned. Writer: MeilisearchSyncCheck.
      """

      constraints one_of: [:primary, :replica, :standalone, :build, :serving]
      public? true
    end

    attribute :received_hwm, :string do
      description "Latest meili snapshot HWM received on this host (replica). Source: fusebox meili_replica_state. Writer: MeilisearchSyncCheck."
      public? true
    end

    attribute :adopted_hwm, :string do
      description "HWM the replica's live clone is currently serving. Source: fusebox meili_replica_state. Replica lag = received_hwm vs adopted_hwm. Writer: MeilisearchSyncCheck."
      public? true
    end

    # Robust active/active convergence (supersedes B-195): a per-node FACETED
    # digest of the index — `%{"total" => n, "jurisdiction" => %{"us" => …}, …}` —
    # from one meili facet query per node. Comparing totals only hides "same count,
    # different docs"; comparing facets catches *where* two nodes diverge (e.g. one
    # missing all US docs) and by how much. `/drift` renders it; the cross-node
    # delta drives the convergence alert + (later) the per-partition auto-heal.
    attribute :facet_digest, :map do
      description "Per-node faceted index digest (total + counts by jurisdiction/status/source). Writer: MeilisearchSyncCheck."
      public? true
    end

    timestamps()
  end

  identities do
    identity :unique_server, [:server_name]
  end
end
