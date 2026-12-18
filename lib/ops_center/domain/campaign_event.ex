defmodule OpsCenter.Domain.CampaignEvent do
  @moduledoc """
  Durable, append-only observation envelope for a campaign (B-3260).

  One row per observation, joined on `project_slug` + `bucket` (never on visitor
  identity). `(source, source_ref)` is unique so a redelivered webhook or a
  retried export cannot double-count. `payload` must not contain IP, user
  agent, user ids, salts or visitor digests — those stay in the edge collector.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @sources [
    :app_metrics,
    :traffic,
    :deploy,
    :forge,
    :linkedin,
    :x,
    :gsc,
    :email
  ]

  @trust [:first_party, :vendor_reported]
  @grains [:minute5, :hourly, :daily]
  @classes [:human, :bot, :excluded, :live]
  @value_kinds [:count, :ratio, :duration, :money_band]

  @doc "Known event sources. Unknown sources are rejected at the boundary."
  def sources, do: @sources
  def grains, do: @grains
  def classes, do: @classes
  def value_kinds, do: @value_kinds
  def trusts, do: @trust

  postgres do
    table "campaign_events"
    repo OpsCenter.Repo

    references do
      reference :campaign, on_delete: :delete
    end

    custom_indexes do
      # All business joins are on project + time bucket, never visitor identity.
      index [:project_slug, :bucket, :grain]
      index [:campaign_id, :occurred_at]
      index [:artifact_hash, :occurred_at]
      index [:desired_version, :project_slug]
    end
  end

  code_interface do
    define :create
    define :for_campaign, args: [:campaign_id]
    define :recent
  end

  actions do
    defaults [:read]

    create :create do
      primary? true

      accept [
        :campaign_id,
        :source,
        :source_ref,
        :occurred_at,
        :bucket,
        :grain,
        :class,
        :salt_day,
        :project_slug,
        :domain,
        :route,
        :referrer_host,
        :country,
        :status_mix,
        :p95_ms,
        :artifact_hash,
        :desired_version,
        :source_ref_git,
        :placement_name,
        :server_name,
        :campaign_variant,
        :metric_key,
        :value,
        :value_kind,
        :trust,
        :payload
      ]
    end

    read :for_campaign do
      argument :campaign_id, :uuid, allow_nil?: false
      filter expr(campaign_id == ^arg(:campaign_id))
      prepare build(sort: [occurred_at: :desc])
    end

    read :recent do
      prepare build(sort: [occurred_at: :desc], limit: 100)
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
      authorize_if actor_attribute_equals(:platform_role, :mission_user)
    end

    policy action_type(:create) do
      authorize_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :campaign_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :source, :atom do
      constraints one_of: @sources
      allow_nil? false
      public? true
    end

    attribute :source_ref, :string do
      allow_nil? false
      public? true
    end

    attribute :occurred_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :bucket, :utc_datetime_usec do
      public? true
    end

    attribute :grain, :atom do
      constraints one_of: @grains
      public? true
    end

    attribute :class, :atom do
      constraints one_of: @classes
      public? true
    end

    attribute :salt_day, :date do
      public? true
    end

    attribute :project_slug, :string do
      allow_nil? false
      public? true
    end

    attribute :domain, :string do
      public? true
    end

    attribute :route, :string do
      public? true
    end

    attribute :referrer_host, :string do
      public? true
    end

    attribute :country, :string do
      public? true
    end

    attribute :status_mix, :map do
      default %{}
      public? true
    end

    attribute :p95_ms, :integer do
      public? true
    end

    attribute :artifact_hash, :string do
      public? true
    end

    attribute :desired_version, :string do
      public? true
    end

    attribute :source_ref_git, :string do
      public? true
    end

    attribute :placement_name, :string do
      public? true
    end

    attribute :server_name, :string do
      public? true
    end

    attribute :campaign_variant, :string do
      public? true
    end

    attribute :metric_key, :string do
      public? true
    end

    attribute :value, :decimal do
      public? true
    end

    attribute :value_kind, :atom do
      constraints one_of: @value_kinds
      public? true
    end

    attribute :trust, :atom do
      constraints one_of: @trust
      default :first_party
      allow_nil? false
      public? true
    end

    # Non-PII dimensions only. Verified in the context tests.
    attribute :payload, :map do
      default %{}
      public? true
    end

    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :campaign, OpsCenter.Domain.Campaign do
      define_attribute? false
      source_attribute :campaign_id
    end
  end

  identities do
    identity :unique_source_ref, [:source, :source_ref]
  end
end
