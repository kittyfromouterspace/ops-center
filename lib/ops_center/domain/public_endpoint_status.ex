defmodule OpsCenter.Domain.PublicEndpointStatus do
  @moduledoc """
  Persisted HTTPS probe results from `Monitoring.PublicEndpointProbe`.

  One row per probe attempt. Retained for 30 days (pruned daily by
  `OpsCenter.Jobs.PrunePublicEndpointStatus`).

  Used for:
    - Historical "what was edge.example.org returning 6 hours ago" queries
    - Long-term availability trend analysis
    - SliWindow rehydration of SLI A on leader promotion

  See B-019 in the DB backlog (MCP `get_backlog_item`).
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @max_error_length 1000

  postgres do
    table "public_endpoint_status"
    repo OpsCenter.Repo
  end

  code_interface do
    define :record, action: :create
    define :recent_for_domain, action: :recent_for_domain, args: [:domain, :limit]
    define :latest_external_for_domain, action: :latest_external_for_domain, args: [:domain]

    define :recent_external_for_domain,
      action: :recent_external_for_domain,
      args: [:domain, :limit]

    define :prune_older_than, action: :prune_older_than, args: [:cutoff]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [:domain, :probed_at, :status_code, :latency_ms, :outcome, :error, :vantage]
      primary? true

      # B-35: a TLS failure's inspect(reason) runs past 255 characters. Keep
      # the start (it names the error) and bound the row, so a long error can
      # never cost the probe its record.
      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :error) do
          error when is_binary(error) ->
            Ash.Changeset.force_change_attribute(
              changeset,
              :error,
              String.slice(error, 0, @max_error_length)
            )

          _ ->
            changeset
        end
      end
    end

    read :recent_for_domain do
      argument :domain, :string, allow_nil?: false
      argument :limit, :integer, default: 100

      filter expr(domain == ^arg(:domain))
      prepare build(sort: [probed_at: :desc], limit: arg(:limit))
    end

    # The single most recent *external* (witness-sourced) probe for a domain.
    # The inside `PublicEndpointProbe` consults this to defer to the external
    # vantage when it is fresh (B-118 / B-131 — the hairpin pinhole is only a
    # fallback once the db voter is reporting).
    read :latest_external_for_domain do
      argument :domain, :string, allow_nil?: false

      filter expr(domain == ^arg(:domain) and vantage == :external)
      prepare build(sort: [probed_at: :desc], limit: 1)
    end

    # The most recent N *external* probes for a domain. `HAProxyDown` keys off
    # this (external-only) so it reflects the genuinely-outside view and never
    # fires on internal-only names (e.g. `build-agent.internal`) that the inside
    # fallback probes but the witness never sees.
    read :recent_external_for_domain do
      argument :domain, :string, allow_nil?: false
      argument :limit, :integer, default: 3

      filter expr(domain == ^arg(:domain) and vantage == :external)
      prepare build(sort: [probed_at: :desc], limit: arg(:limit))
    end

    destroy :prune_older_than do
      argument :cutoff, :utc_datetime_usec, allow_nil?: false

      filter expr(probed_at < ^arg(:cutoff))
    end
  end

  policies do
    policy action_type(:create) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if OpsCenter.Access.Checks.FleetOperator
    end

    policy action_type(:destroy) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :domain, :string do
      allow_nil? false
      description "The domain that was probed (e.g. 'ops-center.example.org')"
    end

    attribute :probed_at, :utc_datetime_usec do
      allow_nil? false
      description "When the probe was executed"
    end

    attribute :status_code, :integer do
      allow_nil? true
      description "HTTP status code returned, nil if connection failed"
    end

    attribute :latency_ms, :integer do
      allow_nil? false
      description "Round-trip time in milliseconds"
    end

    attribute :outcome, :atom do
      allow_nil? false
      constraints one_of: [:ok, :error]
      description "Probe result: :ok (reachable, 2xx/3xx) or :error"
    end

    attribute :error, :string do
      allow_nil? true
      description "Error message if outcome is :error, nil otherwise"
    end

    attribute :vantage, :atom do
      allow_nil? false
      default :internal
      constraints one_of: [:internal, :external]

      description """
      Where the probe ran from. `:external` — the genuinely-outside the db voter
      witness prober (B-118), the authoritative source. `:internal` — the
      legacy in-cluster `PublicEndpointProbe`, which probes through the host's
      own edge (hairpin) and is only a fallback when no fresh external result
      exists.
      """
    end
  end
end
