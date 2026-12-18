defmodule OpsCenter.Domain.CampaignActivity do
  @moduledoc """
  Append-only audit trail for campaign lifecycle transitions (B-3260).

  Mirrors `OpsCenter.Planning.BacklogActivity`: only `:read` and `:create` are
  exposed, and every row carries the actor and the from/to stage so a campaign
  timeline can be reconstructed after the fact.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @actions [
    :filed,
    :stage_changed,
    :approved,
    :paused,
    :resumed,
    :blocked,
    :verdict,
    :event_recorded
  ]

  @doc "The set of recordable campaign activity verbs."
  def actions, do: @actions

  postgres do
    table "campaign_activity"
    repo OpsCenter.Repo

    references do
      reference :campaign, on_delete: :delete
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
        :actor_email,
        :action,
        :from_stage,
        :to_stage,
        :summary,
        :metadata
      ]
    end

    read :for_campaign do
      argument :campaign_id, :uuid, allow_nil?: false
      filter expr(campaign_id == ^arg(:campaign_id))
      prepare build(sort: [inserted_at: :desc])
    end

    read :recent do
      prepare build(sort: [inserted_at: :desc], limit: 100)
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

    # Nullable: system and forge-sourced writes have no operator session.
    attribute :actor_email, :string do
      public? true
    end

    attribute :action, :atom do
      constraints one_of: @actions
      allow_nil? false
      public? true
    end

    attribute :from_stage, :atom do
      public? true
    end

    attribute :to_stage, :atom do
      public? true
    end

    attribute :summary, :string do
      public? true
    end

    attribute :metadata, :map do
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
end
