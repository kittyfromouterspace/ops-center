defmodule OpsCenter.Domain.Database do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Domain.Database
  alias OpsCenter.Infrastructure.PostgresMonitor

  postgres do
    table "databases"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :create
    define :update
    define :upsert_from_pg
    define :upsert_from_mariadb
    define :upsert_from_redis
    define :set_primary
    define :record_backup
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :name,
        :owner,
        :size_mb,
        :connection_count,
        :primary_server_id,
        :status,
        :replication_lag_seconds,
        :last_backup_at,
        :metadata,
        :engine
      ]
    end

    create :upsert_from_pg do
      accept [
        :name,
        :owner,
        :size_mb,
        :connection_count,
        :replication_lag_seconds,
        :status,
        :metadata,
        :max_connections,
        :pgbouncer_cl_waiting
      ]

      upsert? true
      upsert_identity :unique_name

      upsert_fields [
        :owner,
        :size_mb,
        :connection_count,
        :replication_lag_seconds,
        :status,
        :metadata,
        :max_connections,
        :pgbouncer_cl_waiting
      ]
    end

    # B-4732: SQL host-service counterpart of upsert_from_pg. Split actions
    # keep each monitor from writing the other's rows. The engine is the
    # host's (:mariadb or :mysql), part of the identity.
    create :upsert_from_mariadb do
      accept [
        :name,
        :engine,
        :owner,
        :size_mb,
        :connection_count,
        :replication_lag_seconds,
        :metadata,
        :status
      ]

      upsert? true
      upsert_identity :unique_name

      upsert_fields [
        :owner,
        :size_mb,
        :connection_count,
        :replication_lag_seconds,
        :metadata,
        :status
      ]

      validate attribute_in(:engine, [:mariadb, :mysql])
    end

    # One row per project ACL user on the Redis host service. The instance
    # is shared and keys are not prefixed per user, so there is no size;
    # metadata names the instance.
    create :upsert_from_redis do
      accept [:name, :connection_count, :metadata, :status]

      upsert? true
      upsert_identity :unique_name
      upsert_fields [:connection_count, :metadata, :status]

      change set_attribute(:engine, :redis)
    end

    # B-2612: the ONLY writer of `primary_server_id`. Narrow on purpose:
    # `upsert_from_pg` must not touch it, or a minute without a confirmed
    # Patroni leader would blank it. DatabaseMonitor calls this only when a
    # quorum-confirmed leader maps to a known server, and only on change.
    update :set_primary do
      accept [:primary_server_id]
    end

    # B-821: the ONLY writer of `last_backup_at` in the steady state.
    #
    # Deliberately narrow. `upsert_from_pg` (the DatabaseMonitor) already omits
    # `last_backup_at` from its `upsert_fields`, so the two writers cannot fight
    # (§4 invariant 1): the pg monitor owns size/connections/lag, the backup
    # reporter owns "when was this last successfully dumped".
    #
    # Only a SUCCESSFUL dump calls this. That is what makes a partial backup run
    # visible: the databases that failed simply do not get their timestamp
    # advanced, so they age out and alert individually. Before B-821 the nightly
    # run reported overall success while silently omitting example_app and
    # ops_center for two weeks — an aggregate "backup ok" flag would have
    # reproduced exactly that lie.
    # B-45: `engine` (default :postgresql) picks the (engine, name) row, so a
    # MySQL dump from the db voter never lands on a PostgreSQL row of the same
    # name.
    create :record_backup do
      accept [:name, :engine, :last_backup_at]

      upsert? true
      upsert_identity :unique_name
      upsert_fields [:last_backup_at]
    end

    update :update do
      accept [
        :name,
        :owner,
        :size_mb,
        :connection_count,
        :primary_server_id,
        :status,
        :replication_lag_seconds,
        :last_backup_at,
        :metadata
      ]
    end

    action :stats, :map do
      argument :database_id, :uuid, allow_nil?: false

      run fn input, _context ->
        db = Ash.get!(Database, input.arguments.database_id, authorize?: false)

        stats =
          case PostgresMonitor.get_database_stats(db.name) do
            {:ok, s} -> s
            {:error, _} -> %{}
          end

        {:ok, %{database_id: input.arguments.database_id, stats: stats}}
      end
    end

    action :connections, :map do
      argument :database_id, :uuid, allow_nil?: false

      run fn input, _context ->
        db = Ash.get!(Database, input.arguments.database_id, authorize?: false)

        conns =
          case PostgresMonitor.get_connections(db.name) do
            {:ok, c} -> c
            {:error, _} -> []
          end

        {:ok, %{database_id: input.arguments.database_id, connections: conns}}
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
      authorize_if OpsCenter.Access.Checks.FleetOperator
      # Mission users can see databases used by their projects
      authorize_if expr(exists(projects.memberships, user_id == ^actor(:id)))
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action([:stats, :connections]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
    end

    attribute :owner, :string do
      public? true
    end

    attribute :size_mb, :integer do
      public? true
    end

    attribute :connection_count, :integer do
      public? true
    end

    # B-054: server-wide max_connections setting (from pg_settings).
    # Updated once per DatabaseMonitor run; changes only on server restart.
    attribute :max_connections, :integer do
      public? true
    end

    # B-054: PgBouncer clients waiting for a connection.
    # nil when PgBouncer is unreachable (e.g. dev environment).
    attribute :pgbouncer_cl_waiting, :integer do
      public? true
    end

    attribute :primary_server_id, :uuid do
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:online, :offline, :replicating]
      default :offline
      public? true
    end

    # B-4732: which engine serves this database. PostgreSQL (Patroni/PgBouncer)
    # remains the Elixir/Python default; MariaDB (host-managed quadlet behind
    # HAProxy :3306) serves the PHP/Node fleets. Routing/monitoring split on this.
    attribute :engine, :atom do
      constraints one_of: [:postgresql, :mariadb, :mysql, :redis]
      default :postgresql
      allow_nil? false
      public? true
    end

    attribute :replication_lag_seconds, :integer do
      public? true
    end

    attribute :last_backup_at, :utc_datetime do
      public? true
    end

    attribute :metadata, :map do
      default %{}
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :primary_server, OpsCenter.Domain.Server do
      define_attribute? false
    end

    has_many :projects, OpsCenter.Domain.Project
  end

  identities do
    # A MySQL database and a Redis user may share a project's name.
    identity :unique_name, [:engine, :name]
  end
end
