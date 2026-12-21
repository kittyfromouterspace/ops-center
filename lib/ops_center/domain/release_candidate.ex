defmodule OpsCenter.Domain.ReleaseCandidate do
  @moduledoc """
  B-4874: one signed platform release this installation found, and how far
  it got. `OpsCenter.ReleaseChannel.Rollout` advances it one step per tick:

      discovered → building → ready → awaiting_approval → rolling_out → done
                                 ↘ (notify: stays ready)

  and ends in `rejected` (a tag failed verification, or the approval was
  rejected), `failed` (a build or a rollout step failed or timed out),
  `rolled_back` (a channel deploy regressed and RollbackWatch repinned), or
  `superseded` (a newer release was found before this one rolled out).

  * `tags` — `%{project_slug => tag commit}` as listed on the repo.
  * `artifacts` — `%{project_slug => artifact hash}` of the verified builds.
  * `steps` — rollout progress, `%{project_slug => %{"state", "at", …}}`.
  * `events` — append-only log `[%{"at", "event", "detail"}]` for the 2 AM reader.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @states [
    :discovered,
    :building,
    :ready,
    :awaiting_approval,
    :rolling_out,
    :done,
    :rejected,
    :failed,
    :rolled_back,
    :superseded
  ]

  @open_states [:discovered, :building, :ready, :awaiting_approval, :rolling_out]

  postgres do
    table "release_candidates"
    repo OpsCenter.Repo
  end

  code_interface do
    define :discover
    define :record
  end

  actions do
    defaults [:read]

    create :discover do
      accept [:version, :tags, :breaking_migrations, :events]
      upsert? true
      upsert_identity :unique_version
      upsert_fields []
    end

    update :record do
      require_atomic? false

      accept [
        :state,
        :artifacts,
        :steps,
        :approval_proposal_id,
        :error,
        :events,
        :finished_at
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
      authorize_if OpsCenter.Access.Checks.FleetOperator
    end

    policy action_type([:create, :update]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :version, :string do
      allow_nil? false
      public? true
    end

    attribute :state, :atom do
      allow_nil? false
      public? true
      default :discovered
      constraints one_of: @states
    end

    attribute :tags, :map do
      allow_nil? false
      public? true
      default %{}
    end

    attribute :artifacts, :map do
      allow_nil? false
      public? true
      default %{}
    end

    attribute :steps, :map do
      allow_nil? false
      public? true
      default %{}
    end

    attribute :breaking_migrations, :boolean do
      allow_nil? false
      public? true
      default false
    end

    attribute :approval_proposal_id, :uuid, public?: true
    attribute :error, :string, public?: true

    attribute :events, {:array, :map} do
      allow_nil? false
      public? true
      default []
    end

    attribute :finished_at, :utc_datetime_usec, public?: true

    timestamps()
  end

  identities do
    identity :unique_version, [:version]
  end

  def states, do: @states
  def open_states, do: @open_states
end
