defmodule OpsCenter.Insight.SituationNotification do
  @moduledoc """
  B-2621: what the SITUATION-based notifier sends.

  One row per send decision: a P1 page, a P2 notify, or a P3/P4 digest line,
  written by `Insight.SituationNotifier` after each correlation run.

  Mode `:shadow` (the default) never delivers anything: the per-alert path
  (`Monitoring.maybe_notify`, logged in `alert_notifications`) keeps paging,
  and `shadow_report/2` compares the two. When the owner switches authority
  (`config :ops_center, :situation_notifications, :authoritative`), rows are
  written with `mode: :live`, pages/notifies carry `delivered_at` (sent at
  decision time) and the daily digest job stamps the digest rows it sent.

  The rows are also the notifier's memory: the latest row per `situation_key`
  decides whether a P2 has already been announced, or a P1 already paged.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "situation_notifications"
    repo OpsCenter.Repo

    custom_indexes do
      index [:situation_key, :inserted_at]
      index [:inserted_at]
    end
  end

  code_interface do
    define :create
  end

  actions do
    defaults [:read]

    create :create do
      accept [
        :situation_id,
        :situation_key,
        :kind,
        :reason,
        :band,
        :score,
        :title,
        :ownership,
        :entities,
        :mode,
        :delivered_at
      ]
    end

    # B-2621 switch: the daily digest job stamps the digest rows it sent.
    update :mark_delivered do
      accept []
      # B-2768: expr(now()) does not evaluate inside set_attribute (it cast
      # the LITERAL and failed every day) — set the value directly. This is a
      # single-row job action, so opting out of atomics is fine.
      require_atomic? false

      change fn changeset, _context ->
        Ash.Changeset.force_change_attribute(changeset, :delivered_at, DateTime.utc_now())
      end
    end

    # B-2621: the shadow week, alert path vs situation path. Read-only.
    action :shadow_report, :map do
      argument :days, :integer, default: 7, constraints: [min: 1, max: 30]

      run fn input, _ctx ->
        to = DateTime.utc_now()
        from = DateTime.shift(to, day: -(input.arguments.days || 7))
        {:ok, OpsCenter.Insight.SituationNotifier.shadow_report(from, to)}
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type([:read, :action]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if actor_attribute_equals(:platform_role, :user)
    end

    policy action_type(:create) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :situation_id, :uuid, allow_nil?: false, public?: true
    attribute :situation_key, :string, allow_nil?: false, public?: true

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:page, :notify, :digest]
    end

    attribute :reason, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:new, :worsened, :reminder, :daily]
    end

    attribute :band, :string, allow_nil?: false, public?: true
    attribute :score, :integer, public?: true
    attribute :title, :string, public?: true
    attribute :ownership, :string, public?: true
    attribute :entities, {:array, :string}, allow_nil?: false, default: [], public?: true

    attribute :mode, :atom do
      allow_nil? false
      default :shadow
      public? true
      constraints one_of: [:shadow, :live]
    end

    # B-2621 switch: when the row was actually DELIVERED (a page/notify in
    # `:authoritative` mode, or a digest line the daily job sent). Shadow rows
    # stay nil forever — they are what WOULD have been sent.
    attribute :delivered_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at
  end
end
