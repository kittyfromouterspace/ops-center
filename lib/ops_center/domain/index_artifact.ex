defmodule OpsCenter.Domain.IndexArtifact do
  @moduledoc """
  An immutable, content-addressed Meilisearch index snapshot (B-094).

  One row per sha256. The snapshot file lives at
  `/var/lib/firecracker/artifacts/meilisearch/<artifact_hash>.snapshot` on every
  server in `present_on_servers`. It is simultaneously the **backup baseline** and
  the **cold-start source**: a node imports the snapshot, then tails parquet from
  the position it was cut at (B-094 chunk 3).

  Recorded by `OpsCenter.Monitoring.TelemetryHandler` from fusebox's
  `[:fusebox, :meilisearch_snapshot, :published]` event — the publishing server
  registers the hash and is marked present; peers are added as distribution
  succeeds. Content-addressed: the hash IS the identity; never overwritten, so a
  corrupt snapshot can't clobber a good one.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "index_artifacts"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :for_hash, args: [:artifact_hash]
    define :create
    define :mark_present_on
    define :backfill_metadata
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:artifact_hash, :slug, :size_bytes, :present_on_servers, :cut_at]
    end

    read :for_hash do
      argument :artifact_hash, :string, allow_nil?: false
      get? true
      filter expr(artifact_hash == ^arg(:artifact_hash))
    end

    update :backfill_metadata do
      # Fill size_bytes / cut_at on rows recorded before the publisher event
      # carried them (pre-2026-06-07 events had neither). Never overwrites a
      # non-nil value — the snapshot file is immutable, so first record wins.
      require_atomic? false
      accept [:size_bytes, :cut_at]

      change fn changeset, _context ->
        Enum.reduce([:size_bytes, :cut_at], changeset, fn field, cs ->
          if is_nil(Ash.Changeset.get_data(cs, field)) do
            cs
          else
            Ash.Changeset.clear_change(cs, field)
          end
        end)
      end
    end

    update :mark_present_on do
      require_atomic? false
      argument :server_name, :string, allow_nil?: false

      change fn changeset, _context ->
        existing = Ash.Changeset.get_attribute(changeset, :present_on_servers) || []
        server = Ash.Changeset.get_argument(changeset, :server_name)

        if server in existing do
          changeset
        else
          Ash.Changeset.change_attribute(changeset, :present_on_servers, existing ++ [server])
        end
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
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :artifact_hash, :string do
      description "sha256 hex of the snapshot. Immutable; the content-addressed identity."
      allow_nil? false
      public? true
    end

    attribute :slug, :string do
      description "Artifact namespace. Always \"meilisearch\" today."
      default "meilisearch"
      allow_nil? false
      public? true
    end

    attribute :size_bytes, :integer do
      description "Snapshot file size in bytes. Single writer: TelemetryHandler on first record."
      public? true
    end

    attribute :present_on_servers, {:array, :string} do
      description "Server names where the snapshot file is on disk. Writer: TelemetryHandler (publishing server + distributed peers)."
      default []
      public? true
    end

    attribute :cut_at, :utc_datetime_usec do
      description "When the snapshot was cut (the parquet high-water-mark it carries)."
      public? true
    end

    timestamps()
  end

  identities do
    identity :unique_hash, [:artifact_hash]
  end
end
