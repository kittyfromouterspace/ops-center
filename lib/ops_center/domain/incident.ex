defmodule OpsCenter.Domain.Incident do
  @moduledoc """
  Post-incident review rows, auto-created when an alert resolves.

  The `IncidentDraftWorker` assembles a markdown draft from data we
  already store: alert notifications, reconciler decisions, peer health
  snapshots, and swap phase transitions. A human (or the incident reviewer
  agent, shadow-reviewed by default) writes the post-mortem before publishing.

  ## State machine

  - `:draft` — auto-generated, editable; a shadow review also lives here until a
    human publishes
  - `:published` — signed off (by a human, or by the agent under Gate B); the
    row is the anchor and the source of truth
  - `:discarded` — not published; a human dismissal with any reason other than
    the internal collapse reasons is also an anchor

  ## One draft per episode (2026-12-09)

  A draft is generated when an alert RESOLVES, and an alert can resolve many
  times for one `first_failed_at` (a flap, a re-resolve, a reconciler retry).
  The worker used to insert unconditionally, so one episode could carry 117
  drafts. The partial unique index `incidents_one_draft_per_episode` makes
  `(alert_id, opened_at)` unique among `:draft` rows; the worker treats a hit
  as "already written up" and returns the existing draft. A genuinely new
  episode has a new `opened_at` and therefore gets its own draft.

  ## One story per series (2026-12-10)

  Episodes group into a **series** by `series_key` (`<rule_module>|<scope_key>`).
  A series' first review is its **anchor**; later episodes are recurrences
  (`recurrence_count` moves, one capped timeline line is appended, no new
  draft). The review queue is one row per series, worst-first. Publishing
  writes the database row and supersedes siblings — `docs/incidents/*.md` is a
  cold archive (not yet auto-exported — the database row is currently the
  only copy), and a published row is ingested into fleet
  memory live. The reviewed write-up carries `published_at`, `reviewed_by_kind`
  and `follow_up_numbers`; the follow-ups themselves are
  `ops-incident-followups` backlog tickets.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshJsonApi.Resource],
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "incidents"
    repo OpsCenter.Repo

    # A second draft for the same episode is the bug that produced 1,064 rows
    # for 208 alerts (2026-12-09): the worker inserted on every resolve. The
    # partial unique index below makes "one draft per (alert_id, opened_at)"
    # a database invariant; this maps its violation to the `alert_id` field so
    # `Incident.create/2` returns a legible error instead of a raw constraint
    # crash.
    unique_index_names [
      {[:alert_id, :opened_at], "incidents_one_draft_per_episode"}
    ]

    custom_indexes do
      # `status = 'draft'` is deliberate: published/discarded rows are history
      # (and a recurrence after a write-up is allowed to create a fresh draft
      # until the series anchor lands). Only the live queue is constrained.
      index [:alert_id, :opened_at],
        unique: true,
        name: "incidents_one_draft_per_episode",
        where: "status = 'draft'"

      # The queue is a GROUP BY series_key with a first/last episode per
      # group; this index makes both the grouping and the newest-first
      # primary-row lookup a range scan instead of a sort over every row.
      index [:series_key, :opened_at], name: "incidents_series_opened_at"

      # `unreviewed` and the queue's status filters scan by status; there is no
      # index on the table today beyond the phase-0 partial unique.
      index [:status], name: "incidents_status"
    end
  end

  # Mobile read API (B-158): routes are declared on the domain (§ json_api).
  json_api do
    type "incident"
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :create
    define :update
    define :unreviewed
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :alert_id,
        :opened_at,
        :resolved_at,
        :mttr_seconds,
        :rule_module,
        :scope_key,
        :series_key,
        :severity_peak,
        :draft_markdown,
        :project_id,
        :category,
        # The recurrence-collapse path inserts the episode already discarded
        # (it is history, not a draft). Keeping it in `create` means one
        # atomic insert instead of draft-then-discard, which could leave a
        # stray queue item if the second write failed.
        :status,
        :discarded_reason,
        :superseded_by_id
      ]
    end

    update :update do
      require_atomic? false

      accept [
        :draft_markdown,
        :reviewed_at,
        :reviewed_by_user_id,
        :reviewed_by_kind,
        :published_at,
        :agent_reviewed_at,
        :publisher_user_id,
        :status,
        :superseded_by_id,
        :discarded_reason,
        :series_key,
        :recurrence_count,
        :last_recurred_at,
        :follow_up_numbers
      ]
    end

    read :unreviewed do
      filter expr(status == :draft)
      prepare build(sort: [opened_at: :desc])
    end

    # --- Series review queue (2026-12-10) ---------------------------------
    #
    # Both are generic actions returning maps: the queue is a GROUP BY, and a
    # read action would serialize every public attribute of a row we are not
    # returning anyway (B-801's payload lesson). The work lives in
    # `OpsCenter.IncidentQueue`; these wrappers exist so the tools are
    # authorized and reachable as ordinary Ash actions.
    action :review_queue, :map do
      description "One row per unwritten incident series, worst-first, keyset-paged."

      argument :limit, :integer do
        allow_nil? true
        constraints min: 1, max: 25
        description "Page size (default 10, max 25)."
      end

      argument :cursor, :string do
        allow_nil? true
        description "The `next_cursor` from the previous page."
      end

      argument :min_drafts, :integer do
        allow_nil? true
        constraints min: 1
        description "Only series with at least this many live drafts."
      end

      argument :rule, :string do
        allow_nil? true
        description "Rule module or short rule name (e.g. \"MeilisearchMemoryHigh\")."
      end

      argument :project, :string do
        allow_nil? true
        description "Project slug."
      end

      argument :category, :string do
        allow_nil? true
        description "Monitoring category (e.g. \"capacity\")."
      end

      argument :since, :string do
        allow_nil? true

        description ~s{Only series whose newest episode opened within this window ("30m", "24h", "7d", "2w").}
      end

      argument :include_anchored, :boolean do
        allow_nil? true
        default false

        description "Also return series that already have a write-up/dismissal (state published/dismissed)."
      end

      run fn input, _context -> OpsCenter.IncidentQueue.queue(input.arguments) end
    end

    action :series_detail, :map do
      description "One incident series: anchor state, recurrence count, and newest episode summaries."

      argument :series_key, :string do
        allow_nil? false
        description "The `series_key` from the queue row."
      end

      argument :limit, :integer do
        allow_nil? true
        constraints min: 1, max: 50
        description "How many episodes to return, newest first (default 20, max 50)."
      end

      run fn input, _context -> OpsCenter.IncidentQueue.detail(input.arguments) end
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
      # A mission_user sees the ones about a project it belongs to.
      authorize_if relates_to_actor_via([:project, :memberships, :user])
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    # The series queue/detail generic actions run raw SQL and discard the
    # actor, so the `:read` policy above never applies to them. Gate them to
    # the same non-mission roles here: a mission-scoped key must not be able
    # to enumerate every project's series or read draft bodies.
    policy action([:review_queue, :series_detail]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if actor_attribute_equals(:platform_role, :user)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :alert_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :opened_at, :utc_datetime do
      allow_nil? false
      public? true
    end

    attribute :resolved_at, :utc_datetime do
      public? true
    end

    attribute :mttr_seconds, :integer do
      public? true
    end

    attribute :rule_module, :string do
      public? true
    end

    attribute :scope_key, :string do
      public? true
    end

    attribute :severity_peak, :atom do
      constraints one_of: [:warning, :critical]
      public? true
    end

    attribute :draft_markdown, :string do
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:draft, :published, :discarded]
      default :draft
      public? true
    end

    attribute :reviewed_at, :utc_datetime do
      public? true
    end

    attribute :reviewed_by_user_id, :uuid do
      public? true
    end

    # `"<rule_module>|<scope_key>"` — the grouping key for a *series*, not an
    # episode (2026-12-10). 208 alerts produced 1,064 rows because every
    # resolve became its own draft; the queue is a list of stories, and this
    # is the story a row belongs to. Set by `IncidentDraftWorker` at creation
    # and backfilled for existing rows. Null when the alert had no
    # `rule_module` metadata, which means the row cannot be grouped (the queue
    # reports those separately rather than guessing).
    attribute :series_key, :string do
      public? true
      allow_nil? true
    end

    # How many later episodes this series produced AFTER its anchor was
    # written. The anchor is the published/dismissed row; recurrences do not
    # create review items, they increment this. A rule that recurs 227 times
    # is itself the finding. Default 0 so an anchor reads correctly the moment
    # it is published.
    attribute :recurrence_count, :integer do
      public? true
      allow_nil? false
      default 0
    end

    attribute :last_recurred_at, :utc_datetime do
      public? true
      allow_nil? true
    end

    # Which kind of author recorded the review. `reviewed_by_user_id` still
    # points at a User row (a seeded `scribe@agent.local` for the agent), so
    # every existing reader keeps working; this field is the honest
    # discriminator, not a nullable-actor workaround.
    attribute :reviewed_by_kind, :atom do
      constraints one_of: [:human, :agent]
      public? true
      allow_nil? true
    end

    # Distinct from `reviewed_at`: a shadow review records an author without
    # publishing, and "published" is the anchor state the queue keys on.
    attribute :published_at, :utc_datetime do
      public? true
      allow_nil? true
    end

    # When an agent authored the current review (2026-12-12). Preserved across
    # a later human publish so a clean shadow→human publish can be told apart
    # from a direct agent publish — the Gate B quality signal. `reviewed_at`
    # alone is overwritten by the publish and cannot reconstruct it.
    attribute :agent_reviewed_at, :utc_datetime do
      public? true
      allow_nil? true
    end

    # Who published the write-up (2026-12-12): the human who pressed Publish
    # for a Gate A shadow review, or the agent user for a Gate B direct
    # publish. `nil` while a shadow review awaits a human.
    attribute :publisher_user_id, :uuid do
      public? true
      allow_nil? true
    end

    # Rendered B-NNN links the review filed. The dedupe key lives on each
    # ticket's `source`; this list is what the write-up shows and what lets a
    # later reader find the follow-ups without searching the backlog.
    attribute :follow_up_numbers, {:array, :string} do
      public? true
      allow_nil? false
      default []
    end

    # Which row absorbed this draft when the episode was collapsed. Kept even
    # though the row is discarded: the cleanup is reversible and auditable
    # (the dedupe migration's down/0 reads it).
    attribute :superseded_by_id, :uuid do
      public? true
      allow_nil? true
    end

    # Why a draft left the queue without becoming a write-up. Reserved values:
    # "duplicate_episode" (cleanup backfill), "superseded" (a sibling became
    # the series row). Free text for the rest; the reviewer's `no_incident`
    # path prefixes "no incident: ".
    attribute :discarded_reason, :string do
      public? true
      allow_nil? true
    end

    # Same meaning as on `Alert`: what kind of work fixes it.
    attribute :category, :atom do
      constraints one_of: OpsCenter.Monitoring.Category.all()
      allow_nil? true
      public? true
    end

    timestamps()
  end

  relationships do
    # The project this is about (nil for host/platform), so the board filter
    # that works on alerts works here too.
    belongs_to :project, OpsCenter.Domain.Project do
      public? true
    end
  end
end
