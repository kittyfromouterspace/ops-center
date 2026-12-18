defmodule OpsCenter.Domain.ProjectGitState do
  @moduledoc """
  B-064: per-project GitHub branch head cache.
  Upserted by GitHubHeadPoller every 5 minutes.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "project_git_states"
    repo OpsCenter.Repo
  end

  code_interface do
    define :get_by_project_id, action: :read, get_by: [:project_id]
    define :upsert
  end

  actions do
    defaults [:read]

    create :upsert do
      accept [
        :project_id,
        :github_sha,
        :github_committed_at,
        :checked_at,
        :error
      ]

      upsert? true
      upsert_identity :unique_per_project

      upsert_fields [
        :github_sha,
        :github_committed_at,
        :checked_at,
        :error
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
      authorize_if relates_to_actor_via([:project, :memberships, :user])
    end

    policy action_type([:create, :update]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :project_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :github_sha, :string do
      public? true
    end

    attribute :github_committed_at, :utc_datetime_usec do
      public? true
    end

    attribute :checked_at, :utc_datetime_usec do
      public? true
    end

    attribute :error, :string do
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project, define_attribute?: false
  end

  identities do
    identity :unique_per_project, [:project_id]
  end
end
