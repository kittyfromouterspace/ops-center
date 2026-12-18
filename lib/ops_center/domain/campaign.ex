defmodule OpsCenter.Domain.Campaign do
  @moduledoc """
  A growth or marketing campaign that is currently in flight (B-3260).

  A campaign is the join key between code (deployments, source refs), human
  approval (the coding-agent service `session_id`/`approval_id`), first-party metrics and
  vendor-reported external observations. It deliberately does not reuse
  `BacklogItem.family`: that field is a nullable free-text epic tag with no
  lifecycle of its own. `family` here is a link back to that tag, not the
  campaign's identity.

  Stage transitions are validated by `OpsCenter.Campaigns.Stages` and written
  through `OpsCenter.Campaigns`, which also appends an activity row. Rows are
  soft-retired via `deleted_at` so the event trail survives.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @stages [
    :draft,
    :proposed,
    :gated,
    :ready,
    :live,
    :observing,
    :evaluating,
    :graduated,
    :abandoned
  ]

  @modes [:off, :propose, :authoritative]

  @doc "All campaign stages, including the terminal `:abandoned`."
  def stages, do: @stages

  @doc "The autonomy modes a campaign can be in."
  def modes, do: @modes

  postgres do
    table "campaigns"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :create
    define :update
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :slug,
        :name,
        :hypothesis,
        :project_slug,
        :family,
        :domain,
        :audience,
        :stage,
        :mode,
        :paused,
        :blocked,
        :paused_at,
        :blocked_reason,
        :stage_entered_at,
        :shadow_until,
        :impact,
        :complexity,
        :owner_email,
        :actor_email,
        :session_id,
        :approval_id,
        :proposal_ref,
        :claim_ref,
        :situation_ref,
        :alert_refs,
        :primary_metric_key,
        :stage_of_product,
        :external_platform,
        :external_campaign_ref,
        :deleted_at
      ]
    end

    update :update do
      require_atomic? false

      accept [
        :name,
        :hypothesis,
        :family,
        :domain,
        :audience,
        :stage,
        :mode,
        :paused,
        :blocked,
        :paused_at,
        :blocked_reason,
        :stage_entered_at,
        :shadow_until,
        :impact,
        :complexity,
        :owner_email,
        :actor_email,
        :session_id,
        :approval_id,
        :proposal_ref,
        :claim_ref,
        :situation_ref,
        :alert_refs,
        :primary_metric_key,
        :stage_of_product,
        :external_platform,
        :external_campaign_ref,
        :deleted_at
      ]
    end

    read :recent do
      prepare build(sort: [stage_entered_at: :desc])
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

    # Internal callers (campaign context, MCP tools) pass `authorize?: false`;
    # this permits the audit writers to append without an operator session.
    policy action_type([:create, :update]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :slug, :string do
      allow_nil? false
      public? true
    end

    attribute :name, :string do
      allow_nil? false
      public? true
    end

    attribute :hypothesis, :string do
      public? true
    end

    attribute :project_slug, :string do
      allow_nil? false
      public? true
    end

    # Link to the epic tag on BacklogItem, not a lifecycle of its own.
    attribute :family, :string do
      public? true
    end

    attribute :domain, :string do
      public? true
    end

    attribute :audience, :atom do
      constraints one_of: [:internal, :public]
      public? true
    end

    attribute :stage, :atom do
      constraints one_of: @stages
      default :draft
      allow_nil? false
      public? true
    end

    attribute :mode, :atom do
      constraints one_of: @modes
      default :off
      allow_nil? false
      public? true
    end

    attribute :paused, :boolean do
      default false
      allow_nil? false
      public? true
    end

    attribute :blocked, :boolean do
      default false
      allow_nil? false
      public? true
    end

    attribute :paused_at, :utc_datetime_usec do
      public? true
    end

    attribute :blocked_reason, :string do
      public? true
    end

    attribute :stage_entered_at, :utc_datetime_usec do
      public? true
    end

    attribute :shadow_until, :utc_datetime_usec do
      public? true
    end

    attribute :impact, :integer do
      public? true
    end

    attribute :complexity, :integer do
      public? true
    end

    attribute :owner_email, :string do
      public? true
    end

    attribute :actor_email, :string do
      public? true
    end

    attribute :session_id, :string do
      public? true
    end

    attribute :approval_id, :string do
      public? true
    end

    attribute :proposal_ref, :string do
      public? true
    end

    attribute :claim_ref, :string do
      public? true
    end

    attribute :situation_ref, :string do
      public? true
    end

    # Map rather than a list so the keys can name the kind of ref (alert,
    # change, issue) without an extra table.
    attribute :alert_refs, :map do
      default %{}
      public? true
    end

    attribute :primary_metric_key, :string do
      public? true
    end

    attribute :stage_of_product, :string do
      public? true
    end

    attribute :external_platform, :string do
      public? true
    end

    attribute :external_campaign_ref, :string do
      public? true
    end

    attribute :deleted_at, :utc_datetime_usec do
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    has_many :activities, OpsCenter.Domain.CampaignActivity, destination_attribute: :campaign_id

    has_many :events, OpsCenter.Domain.CampaignEvent, destination_attribute: :campaign_id
  end

  identities do
    identity :unique_slug, [:slug]
  end
end
