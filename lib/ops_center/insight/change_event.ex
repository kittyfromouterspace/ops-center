defmodule OpsCenter.Insight.ChangeEvent do
  @moduledoc """
  B-2479 (follow-up): one config / secret / binding write, recorded by NAME.

  These writes reshape what a project runs with, and until now they only reached
  the Logger. Each row records WHAT changed — the config key names, the secret's
  `service/key`, the binding's env var — and never a value: not a config value,
  not a secret, not a ciphertext. Written by
  `OpsCenter.Insight.Changes.EmitChange` on the resource actions themselves, so
  the UI, the MCP FleetControl tools and release tasks are all covered. Each row
  also emits a `:change` signal (`source_ref: "change_events:<id>"`) for the
  timeline and the `change_proximity` correlator rule.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "change_events"
    repo OpsCenter.Repo

    custom_indexes do
      index [:occurred_at]
      index [:project_slug, :occurred_at]
    end
  end

  code_interface do
    define :create
  end

  actions do
    defaults [:read]

    create :create do
      accept [:kind, :action, :project_slug, :subjects, :actor, :occurred_at]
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
    end

    policy action_type(:create) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:config, :secret, :binding]
    end

    attribute :action, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:create, :update, :destroy]
    end

    attribute :project_slug, :string, public?: true
    # NAMES only: config keys, `service/key`, env var names. Never values.
    attribute :subjects, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :actor, :string, public?: true

    attribute :occurred_at, :utc_datetime_usec,
      allow_nil?: false,
      default: &DateTime.utc_now/0,
      public?: true

    create_timestamp :inserted_at
  end
end
