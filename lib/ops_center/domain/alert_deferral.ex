defmodule OpsCenter.Domain.AlertDeferral do
  @moduledoc """
  B-3224: a recorded decision to live with an alert until a review date.

  An ack says "I saw this" and expires in seven days, so the agent re-acked
  human-owned alerts (major-version notices, the 80-day scraper) every week
  forever — the board looked clean and the age was invisible. A deferral says
  WHO decided, WHY, and WHEN it comes back. While active the alert is shown
  as deferred, not acked; when `review_by` passes it surfaces again.

  Scope is `{alert_type, scope_key}` — the same identity an alert uses — so a
  deferral survives the alert being resolved and re-fired.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @max_review_days 365

  postgres do
    table "alert_deferrals"
    repo OpsCenter.Repo
  end

  code_interface do
    define :defer
    define :active
  end

  actions do
    defaults [:read, :destroy]

    create :defer do
      accept [:alert_type, :scope_key, :decision, :owner, :review_by, :backlog_ticket]

      validate string_length(:decision, min: 10)

      validate fn changeset, _context ->
        review_by = Ash.Changeset.get_attribute(changeset, :review_by)
        today = Date.utc_today()

        cond do
          is_nil(review_by) ->
            :ok

          Date.compare(review_by, today) != :gt ->
            {:error, field: :review_by, message: "must be in the future"}

          Date.diff(review_by, today) > @max_review_days ->
            {:error, field: :review_by, message: "must be within #{@max_review_days} days"}

          true ->
            :ok
        end
      end

      change fn changeset, context ->
        case context.actor do
          %{email: email} when not is_nil(email) ->
            Ash.Changeset.force_change_attribute(changeset, :created_by_email, to_string(email))

          _ ->
            changeset
        end
      end
    end

    read :active do
      filter expr(review_by >= today())
      prepare build(sort: [review_by: :asc])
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

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :alert_type, :string do
      allow_nil? false
      public? true
    end

    attribute :scope_key, :string do
      allow_nil? false
      public? true
    end

    attribute :decision, :string do
      allow_nil? false
      public? true
    end

    attribute :owner, :string do
      allow_nil? false
      public? true
    end

    attribute :review_by, :date do
      allow_nil? false
      public? true
    end

    attribute :backlog_ticket, :string do
      public? true
    end

    attribute :created_by_email, :string do
      public? true
    end

    timestamps()
  end

  identities do
    identity :unique_alert_scope, [:alert_type, :scope_key]
  end
end
