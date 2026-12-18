defmodule OpsCenter.Domain.AdvisoryWaiver do
  @moduledoc """
  A recorded "this advisory does not affect us" for one dependency advisory.

  ## Why

  An advisory can match a locked version and still not apply: cloak 1.1.4's
  EEF-CVE-2026-95105 is in the AES-CTR cipher, and every fleet app uses
  AES-GCM. The only tool for that was a 7-day alert ack, so the agent re-acked
  the same five alerts every week (2026-10-07 onwards), and the board could not
  tell "nobody looked" from "looked, not affected".

  `DependencyFreshnessCheck` drops a waived advisory before it builds findings.
  If every advisory on a package is waived, the package has no finding, and the
  same sweep resolves its alert (B-1430).

  ## Bounds

  * `reason` is required: it is the record of WHY it does not apply.
  * `review_by` is required and at most #{180} days out. When it passes, the
    waiver stops applying and the alert comes back, so a waiver is re-confirmed
    rather than forgotten (the same principle as the 7-day ack cap).
  * `project_slug` nil means every project.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @max_review_days 180

  postgres do
    table "advisory_waivers"
    repo OpsCenter.Repo
  end

  code_interface do
    define :waive
    define :active
  end

  actions do
    defaults [:read, :destroy]

    create :waive do
      accept [:package_name, :advisory_id, :project_slug, :reason, :review_by]

      validate string_length(:reason, min: 10)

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
      # `today()`, not `^Date.utc_today()`: a pinned value in the DSL is taken
      # at COMPILE time, so lapsed waivers stayed active until the next build
      # (caught 2026-10-26 when the test crossed midnight after a compile).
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

    attribute :package_name, :string do
      allow_nil? false
      public? true
    end

    attribute :advisory_id, :string do
      allow_nil? false
      public? true
      description "The advisory's id as the alert shows it (GHSA-…, EEF-CVE-…, ALPINE-CVE-…)."
    end

    attribute :project_slug, :string do
      public? true
      description "nil = every project."
    end

    attribute :reason, :string do
      allow_nil? false
      public? true
    end

    attribute :review_by, :date do
      allow_nil? false
      public? true
    end

    attribute :created_by_email, :string do
      public? true
    end

    timestamps()
  end

  @doc "The longest a waiver may run before it must be re-confirmed."
  def max_review_days, do: @max_review_days

  @doc """
  Is this advisory waived for this project? (pure)

  `waivers` are the ACTIVE ones (the `:active` read already drops lapsed rows).
  """
  @spec waived?([map()], String.t(), String.t(), String.t()) :: boolean()
  def waived?(waivers, package_name, advisory_id, project_slug) do
    Enum.any?(waivers, fn w ->
      w.package_name == package_name and w.advisory_id == advisory_id and
        (is_nil(w.project_slug) or w.project_slug == project_slug)
    end)
  end
end
