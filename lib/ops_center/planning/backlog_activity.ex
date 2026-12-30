defmodule OpsCenter.Planning.BacklogActivity do
  @moduledoc """
  Append-only audit trail for `BacklogItem` lifecycle transitions (B-288).

  Every file/ship/supersede/defer/reopen/comment writes one row here, carrying
  the actor, the action, and — for `:shipped` — the shipped-log narrative that
  the file-based system kept in the README. The DB is the durable record;
  the file tier (`git log` over `docs/backlog/`) was deleted in B-4728.
  Rows are immutable: only `:create` and `:read` are exposed.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Planning,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  # `:claimed` / `:released` / `:implemented_local` are the claim verbs (see
  # `OpsCenter.Planning.BacklogClaim`): who picked the ticket up, who put it
  # down, and whose checkout holds the undeployed code. They carry the claimant
  # (and, on a fork, the other live claimants) in `metadata`.
  @actions [
    :filed,
    :updated,
    :shipped,
    :superseded,
    :deferred,
    :reopened,
    :commented,
    :claimed,
    :released,
    :implemented_local,
    # B-835: deployed and observing, not yet trusted. Distinct from
    # `:implemented_local` (code on a checkout, owed a DEPLOY) — a soak has
    # already deployed and is waiting on evidence, not on a rollout.
    :soaking,
    # B-5422: assignment. Each row names the other party by user id in
    # `metadata`; the note or the decline reason is the summary.
    :assigned,
    :unassigned,
    :accepted,
    :declined,
    # B-5423: the requester took the ticket back before triage.
    :withdrawn
  ]

  @doc "The set of recordable activity verbs."
  def actions, do: @actions

  postgres do
    table "backlog_activities"
    repo OpsCenter.Repo

    references do
      reference :backlog_item, on_delete: :delete

      # No FK for :actor. The relationship exists only so `actor_email` can
      # join to users; a constraint here would make deleting a user fail on
      # audit history that must not be rewritable in the first place, and the
      # migration adding it would trip on any actor_id whose user is already
      # gone. Keeping it ignored means this whole feature needs no migration.
      reference :actor, ignore?: true
    end
  end

  code_interface do
    define :create
    define :for_item, args: [:backlog_item_id]
    define :for_number, args: [:number]
    define :recent
    define :waiting_for_me
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:backlog_item_id, :actor_id, :action, :summary, :metadata]
    end

    read :for_item do
      argument :backlog_item_id, :uuid, allow_nil?: false
      filter expr(backlog_item_id == ^arg(:backlog_item_id))
      prepare build(sort: [inserted_at: :desc])
    end

    # B-799: the same trail addressed by the HUMAN key (B-NNN), because that is
    # the only handle an MCP caller has — it never sees a ticket's UUID. This is
    # what makes `comment_backlog` a two-way surface instead of a write-only
    # one: notes went in and nothing could read them back.
    read :for_number do
      argument :number, :string, allow_nil?: false
      argument :action, :atom, constraints: [one_of: @actions]

      filter expr(
               exists(backlog_item, number == ^arg(:number)) and
                 (is_nil(^arg(:action)) or action == ^arg(:action))
             )

      prepare build(sort: [inserted_at: :desc], load: [:actor_email])
    end

    read :recent do
      prepare build(sort: [inserted_at: :desc], limit: 100)
    end

    # B-78: questions to the actor that the actor has not answered. Only a
    # later comment they wrote on the page is an answer; one over MCP carries
    # their name too, but an agent wrote it with their key.
    read :waiting_for_me do
      filter expr(
               metadata["asked_user_id"] == type(^actor(:id), :string) and
                 not exists(later_comments, actor_id == ^actor(:id) and metadata["via"] == "page")
             )

      prepare build(sort: [inserted_at: :asc], load: [:actor_email, :item_number, :item_title])
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    # Read mirrors BacklogItem (B-5423): staff read every trail, a mission user
    # the trail of a ticket with no mission or of one of their missions. Writes happen only
    # through the parent item's lifecycle actions (system-internal), never an
    # MCP tool, so no public create policy beyond actor presence is needed.
    policy action_type(:read) do
      authorize_if OpsCenter.Access.Checks.BacklogStaff
      authorize_if expr(not exists(backlog_item.projects, true))
      authorize_if expr(exists(backlog_item.projects.memberships, user_id == ^actor(:id)))
      authorize_if expr(backlog_item.requester_id == ^actor(:id))
      authorize_if expr(backlog_item.assignee_id == ^actor(:id))
    end

    policy action_type(:create) do
      authorize_if always()
    end
  end

  # B-4730: narrative activities also push to the item's ticketing
  # provider as external comments (async, best-effort enqueue).
  changes do
    change OpsCenter.Planning.Changes.EnqueueTicketCommentSync, on: [:create]
  end

  attributes do
    uuid_primary_key :id

    attribute :backlog_item_id, :uuid do
      allow_nil? false
      public? true
    end

    # Nullable: system/importer writes have no actor.
    attribute :actor_id, :uuid do
      public? true
    end

    attribute :action, :atom do
      constraints one_of: @actions
      allow_nil? false
      public? true
    end

    # The shipped-log narrative for :shipped; a note for the others.
    attribute :summary, :string do
      public? true
    end

    attribute :metadata, :map do
      default %{}
      public? true
    end

    # WHEN a note was written is not metadata on an audit trail — it is half the
    # content ("is this comment from before or after the incident?"). Ash's
    # `timestamps()` defaults to private, and a private attribute is never
    # serialized, so over MCP the rows came back dateless. Declared explicitly
    # instead of `timestamps()` purely to set `public?`; same columns, same
    # defaults, no migration.
    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :backlog_item, OpsCenter.Planning.BacklogItem do
      define_attribute? false
      source_attribute :backlog_item_id
    end

    # B-78: comments written on the same ticket after this row.
    has_many :later_comments, __MODULE__ do
      source_attribute :backlog_item_id
      destination_attribute :backlog_item_id
      filter expr(action == :commented and inserted_at > parent(inserted_at))
    end

    # Who wrote the row. Nullable — system/importer writes have no actor.
    belongs_to :actor, OpsCenter.Accounts.User do
      define_attribute? false
      source_attribute :actor_id
    end
  end

  aggregates do
    first :item_number, :backlog_item, :number
    first :item_title, :backlog_item, :title

    # The readable form of `actor_id`: a raw UUID answers "was there an actor",
    # never "whose note is this". `authorize? false` deliberately — the User
    # read policy lets a `mission_user` read only THEMSELVES, so an authorized
    # aggregate would blank out attribution based on who is asking, which is the
    # exact failure this closes. An author's email on an audit row they are
    # already allowed to read is not a secret.
    #
    # `public? true` is load-bearing (same trap as BacklogItem's claim
    # aggregates): Ash 3 defaults aggregates private, and a private aggregate is
    # loaded but never serialized — so it would be absent over MCP.
    first :actor_email, :actor, :email do
      public? true
      authorize? false
    end
  end
end
