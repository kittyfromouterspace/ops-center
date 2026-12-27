defmodule OpsCenter.Planning.BacklogItem do
  @moduledoc """
  A backlog ticket (B-NNN) as data (B-287).

  The DB row IS the ticket (B-287): the queue is queryable, role-gated, and
  servable over MCP. The pre-DB markdown file tier was retired by the
  B-287/B-293 migration and its import/export subsystem deleted in B-4728;
  tickets are filed over MCP/UI only, never as files.

  ## Status

  `:open` / `:design` / `:partial` / `:implemented_local` / `:soak` /
  `:deferred` are the live-queue states; `:superseded` stays in the queue until
  its superseder ships; `:shipped` is the archived (history/) state. "Moving to
  history" is a status flip, not a file move — `active/0` vs `history/0` filter
  on it.

  `:implemented_local` means **code complete somewhere, not yet deployed** —
  the state the queue owes a production deploy. *Where* that somewhere is comes
  from `OpsCenter.Planning.BacklogClaim`: `implemented_local_claimants` names
  the `agent@host` whose checkout holds the code (with branch + commit on the
  claim). Setting the status without a claim is still possible for imported /
  legacy rows, and then the attribution is simply empty — an honest "nobody
  said who," not a silent one.

  `:soak` (B-835) means **deployed and observing, not yet trusted** — nearly the
  opposite of `:implemented_local`, and the distinction matters because the two
  owe different things: a deploy versus a decision. Shadow-first is a standing
  contract here, so this is a normal phase rather than an exception: every alert
  rule ships with a `shadow_until/0` flip date, and every converger ships
  `:shadow` before an operator flips it `:authoritative`.

  `soak_until` records when the decision becomes possible and `soak_rule` records
  what is being watched. **Nothing graduates on a date** — `soak_due/0` lists
  what has reached its window so a human can look at what it observed and
  decide. Auto-promoting an unexamined rule to paging is worse than a late
  graduation. Where `soak_rule` names an alert-rule module,
  `Validations.ValidateSoakWindow` refuses a `soak_until` that disagrees with
  that module's `shadow_until/0`, so the ticket and the running system cannot
  drift apart silently.

  ## Who is working on it

  `claimants` / `live_claim_count` (live, non-expired claims) make the working
  set visible: `live_claim_count > 1` is a **fork** — two agents or checkouts on
  one ticket — and the `forked/0` read action lists exactly those. Claims are
  advisory leases, never locks; see `BacklogClaim` for why.

  Lifecycle actions (ship/supersede/defer) + the audit trail land in B-288;
  this resource carries plain `:create`/`:update` plus the status field.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Planning,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Accounts.User
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.Changes.AllocateNumber
  alias OpsCenter.Planning.Changes.AssignmentStep
  alias OpsCenter.Planning.Changes.EnqueueMemorySync
  alias OpsCenter.Planning.Changes.EnqueueTicketSync
  alias OpsCenter.Planning.Changes.LogBacklogActivity
  alias OpsCenter.Planning.Changes.ManageProjectMembership
  alias OpsCenter.Planning.Changes.StampCodeReality
  alias OpsCenter.Planning.Changes.SubmitTicket
  alias OpsCenter.Planning.Changes.WritePageComment
  alias OpsCenter.Planning.InboxTools
  alias OpsCenter.Planning.SummaryPage
  alias OpsCenter.Planning.Validations.AskablePerson
  alias OpsCenter.Planning.Validations.NoSecrets
  alias OpsCenter.Planning.Validations.RequireMission

  # B-835: `:soak` is DEPLOYED AND OBSERVING, NOT YET TRUSTED — a live status,
  # because the ticket still owes the decision at the end of the window.
  #
  # It is not `:implemented_local`, which means "code complete on a named
  # checkout, owed a DEPLOY" — close to the opposite. B-833 sat in that status
  # while fully deployed and verified, which is what prompted this.
  #
  # The phase is not exceptional here, it is the norm: shadow-first is a standing
  # contract. Every alert rule ships with a `shadow_until/0` flip date, and every
  # converger ships `:shadow` before an operator flips it `:authoritative`. Both
  # are "running in production, watched, not yet allowed to act" and neither had
  # any representation in the queue — the dates lived only in code and in ticket
  # prose, so "what can be graduated?" required reading source.
  alias OpsCenter.Planning.Validations.ValidateSoakWindow

  @live_statuses [
    :open,
    :design,
    :partial,
    :implemented_local,
    :soak,
    :deferred,
    :superseded
  ]
  @all_statuses [:shipped | @live_statuses]

  # Loaded on every listing/lookup so "is anyone on this?" and "is there
  # discussion on this?" need no second call.
  @claim_loads [
    :live_claim_count,
    :claimants,
    :implemented_local_claimants,
    :comment_count,
    # B-5424: who asked and who is on it, as labels.
    :requester_email,
    :assignee_email
  ]

  # A single-ticket lookup gets the discussion itself, not just its count
  # (B-799) — reading a ticket and reading what people said about it were two
  # calls, and the second one did not exist.
  @item_loads @claim_loads ++ [comments: [:actor_email]]

  @doc "Statuses that keep an item in the active queue."
  def live_statuses, do: @live_statuses

  postgres do
    table "backlog_items"
    repo OpsCenter.Repo

    # B-5422: no foreign key for the people on a ticket (see the attributes).
    # The relationships exist only to resolve a label.
    references do
      reference :requester, ignore?: true
      reference :assignee, ignore?: true
      reference :assigned_by, ignore?: true
    end

    custom_indexes do
      # Ops-agent findings dedup: at most one LIVE (not shipped) ticket per
      # {trigger_type, trigger_id} source key, so the 15-min ops cron re-filing
      # the same finding collapses onto one ticket instead of spamming the
      # backlog. Partial + unique makes the collapse race-safe; it drops out on
      # ship, so a re-fired finding after resolution can file a fresh ticket.
      # Only ops-agent findings carry a "source" of this shape, so the partial
      # predicate never constrains hand-filed / imported tickets.
      index [:source],
        unique: true,
        name: "backlog_items_ops_agent_finding_source_index",
        where: "family = 'ops-agent-findings' AND status <> 'shipped'"

      # Optimization-mission dedup: the same race-safe collapse as the findings
      # index above, scoped to family "optimization-missions" so the ops agent
      # re-proposing the same {trigger_type, trigger_id} mission lands on one
      # ticket. Drops out on ship, so a re-fired trigger after resolution files a
      # fresh mission. Its own index (not shared) because a mission and a finding
      # can legitimately carry the same source key and must not collide.
      index [:source],
        unique: true,
        name: "backlog_items_optimization_mission_source_index",
        where: "family = 'optimization-missions' AND status <> 'shipped'"

      # Incident-review follow-up dedup (2026-12-10): one LIVE ticket per
      # `incident:<primary_id>:<kind>:<slug>` source, so a reviewer retry after a
      # crashed write collapses onto the existing ticket instead of filing twice.
      # Drops out on ship, exactly like the findings/mission indices. Its own
      # index because a follow-up and a finding may legitimately share a source
      # shape and must not collide.
      index [:source],
        unique: true,
        name: "backlog_items_ops_incident_followup_source_index",
        where: "family = 'ops-incident-followups' AND status <> 'shipped'"

      # B-5422: the inbox and Sent queries.
      index [:assignee_id], where: "assignee_id IS NOT NULL"
      index [:requester_id], where: "requester_id IS NOT NULL"
    end
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :by_number, args: [:number]
    define :create
    define :update
    define :upsert, args: [:number]
    define :active
    define :history
    define :by_project, args: [:project]
    define :search
    define :ship
    define :supersede
    define :defer
    define :reopen
    define :comment
    define :comment_from_page
    define :mark_implemented_local
    define :apply_ticket_sync
    define :apply_inbound
    define :assign, args: [:to]
    define :unassign
    define :accept_assignment
    define :decline_assignment, args: [:reason]
    define :inbox
    define :submit
    define :assign_to_user
    define :triage
    define :withdraw
    define :sent
    define :soak
    define :soaking
    define :soak_due
    define :forked
  end

  actions do
    defaults [:read, :destroy]

    read :by_number do
      get_by :number
      prepare build(load: @item_loads)
    end

    read :active do
      # B-5424: the `assignee` facet of list_backlog.
      argument :assignee_id, :uuid
      argument :unassigned, :boolean

      filter expr(
               status != :shipped and
                 (is_nil(^arg(:assignee_id)) or assignee_id == ^arg(:assignee_id)) and
                 (is_nil(^arg(:unassigned)) or is_nil(assignee_id))
             )

      # The README leverage rule: high impact first, then low complexity first.
      prepare build(sort: [impact: :desc, complexity: :asc, number: :asc], load: @claim_loads)
    end

    # B-835: everything currently soaking, soonest graduation first.
    read :soaking do
      filter expr(status == :soak)
      prepare build(sort: [soak_until: :asc, number: :asc], load: @claim_loads)
    end

    # B-835: soaks whose window has ELAPSED — the ones a human can now decide on.
    #
    # "Can be graduated", never "has been": this read changes nothing. It exists
    # because the graduation dates previously lived only in `shadow_until/0` and
    # ticket prose, so the question "what is ready?" required reading source, and
    # a soak that nobody asked about simply lapsed — the rule stayed in shadow
    # indefinitely, which looks identical to a rule that is working.
    #
    # An open-ended soak (`soak_until` nil) is deliberately excluded: it has no
    # date to have reached.
    read :soak_due do
      filter expr(status == :soak and not is_nil(soak_until) and soak_until <= now())
      prepare build(sort: [soak_until: :asc, number: :asc], load: @claim_loads)
    end

    # Tickets with more than one live claim: two agents / two checkouts on the
    # same work. Claims never refuse (see BacklogClaim), so this is how a fork
    # becomes visible instead of becoming duplicated effort.
    read :forked do
      filter expr(live_claim_count > 1)
      prepare build(sort: [impact: :desc, number: :asc], load: @claim_loads)
    end

    read :history do
      filter expr(status == :shipped)
      prepare build(sort: [updated_at: :desc], load: @claim_loads)
    end

    # B-298: filter by product membership (FK to the Project registry), by slug.
    read :by_project do
      argument :project, :string, allow_nil?: false
      filter expr(exists(projects, slug == ^arg(:project)))
      prepare build(sort: [impact: :desc, complexity: :asc, number: :asc], load: @claim_loads)
    end

    # B-5422: the inbox is a query, not a table. Open tickets (not shipped, not
    # superseded) assigned to the actor and not declined, newest assignment
    # first. With an agent name: tickets addressed to that agent plus those
    # addressed to the user with no agent. Without one: everything addressed to
    # the user, whichever agent it names.
    read :inbox do
      argument :agent, :string
      argument :state, :atom, constraints: [one_of: [:pending, :accepted]]
      argument :project, :string

      filter expr(
               assignee_id == ^actor(:id) and status not in [:shipped, :superseded] and
                 assignment_state in [:pending, :accepted] and
                 (is_nil(^arg(:agent)) or is_nil(assignee_agent) or assignee_agent == ^arg(:agent)) and
                 (is_nil(^arg(:state)) or assignment_state == ^arg(:state)) and
                 (is_nil(^arg(:project)) or exists(projects, slug == ^arg(:project)))
             )

      prepare build(sort: [assigned_at: :desc, number: :asc], load: @claim_loads)
    end

    # B-5422: open tickets the actor asked for, declined ones included: that is
    # where the requester learns of a decline.
    read :sent do
      filter expr(requester_id == ^actor(:id) and status not in [:shipped, :superseded])
      prepare build(sort: [inserted_at: :desc, number: :asc], load: @claim_loads)
    end

    # B-5424: what an admin has to pick up. Open tickets that were declined
    # (the assignee said no), or have no assignee and still need triage.
    read :unowned do
      filter expr(
               status not in [:shipped, :superseded, :deferred] and
                 (assignment_state == :declined or (is_nil(assignee_id) and needs_triage == true))
             )

      prepare build(sort: [inserted_at: :asc, number: :asc], load: @claim_loads)
    end

    # Free-text + faceted search for the MCP tool (B-289). All arguments are
    # optional; a nil argument drops its clause. ILIKE so it's case-insensitive.
    # The `project` facet matches product membership (B-298); `mission_group`
    # matches it transitively (B-311) — any ticket whose related Project is in
    # that family. Distinct from `family`, which is the EPIC grouping on the
    # ticket itself (e.g. "mission-groups"); do not conflate.
    read :search do
      argument :query, :string
      argument :status, :atom
      argument :project, :string
      argument :family, :string
      argument :mission_group, :string
      argument :assignee_id, :uuid
      argument :unassigned, :boolean

      filter expr(
               (is_nil(^arg(:assignee_id)) or assignee_id == ^arg(:assignee_id)) and
                 (is_nil(^arg(:unassigned)) or is_nil(assignee_id)) and
                 (is_nil(^arg(:query)) or
                    fragment("? ILIKE '%' || ? || '%'", title, ^arg(:query)) or
                    fragment("? ILIKE '%' || ? || '%'", body, ^arg(:query)) or
                    fragment("? ILIKE '%' || ? || '%'", number, ^arg(:query))) and
                 (is_nil(^arg(:status)) or status == ^arg(:status)) and
                 (is_nil(^arg(:family)) or family == ^arg(:family)) and
                 (is_nil(^arg(:project)) or exists(projects, slug == ^arg(:project))) and
                 (is_nil(^arg(:mission_group)) or
                    exists(projects, mission_group == ^arg(:mission_group)))
             )

      prepare build(sort: [impact: :desc, complexity: :asc, number: :asc], load: @claim_loads)
    end

    # --- Compact listing surface (B-801) -------------------------------------
    #
    # These wrap the read actions above rather than restating their filters and
    # sorts, and exist because the read actions CANNOT be served compactly:
    # AshAi's serializer emits every public attribute (`load:` only adds), so a
    # listing carried each ticket's full `body` + `code_reality` — 125 kB per
    # default call, measured on prod — and AshAi's invisible 25-row default made
    # that 6.7% of the queue look like all of it.
    #
    # A generic action returning a map is the only place we control the shape.
    # `SummaryPage` supplies the envelope (rows/returned/total/truncated/
    # next_offset) so truncation can never again be silent.

    action :queue, :map do
      description "The active queue as compact rows, leverage-sorted, with an explicit truncation signal."
      argument :limit, :integer, allow_nil?: true, constraints: [min: 1]
      argument :offset, :integer, allow_nil?: true, constraints: [min: 0]

      argument :assignee, :string do
        allow_nil? true
        description ~s(Optional: "me", an e-mail address, or "none" for unassigned tickets.)
      end

      run fn input, context ->
        facets = InboxTools.assignee_facet(input.arguments[:assignee], context.actor)
        SummaryPage.page(__MODULE__, :active, facets, input.arguments, context.actor)
      end
    end

    action :archive, :map do
      description "Shipped/archived tickets as compact rows, newest first."
      argument :limit, :integer, allow_nil?: true, constraints: [min: 1]
      argument :offset, :integer, allow_nil?: true, constraints: [min: 0]

      run fn input, context ->
        SummaryPage.page(__MODULE__, :history, %{}, input.arguments, context.actor)
      end
    end

    # B-835. Two reads, deliberately: "what is soaking" and "what has finished
    # soaking" are different questions, and only the second is a call to action.
    action :soak_queue, :map do
      description "Tickets deployed and observing, soonest graduation first, as compact rows."
      argument :limit, :integer, allow_nil?: true, constraints: [min: 1]
      argument :offset, :integer, allow_nil?: true, constraints: [min: 0]

      run fn input, context ->
        SummaryPage.page(__MODULE__, :soaking, %{}, input.arguments, context.actor)
      end
    end

    action :graduation_queue, :map do
      description "Soaks whose window has elapsed — ready for a graduation decision. Reports only; graduates nothing."
      argument :limit, :integer, allow_nil?: true, constraints: [min: 1]
      argument :offset, :integer, allow_nil?: true, constraints: [min: 0]

      run fn input, context ->
        SummaryPage.page(__MODULE__, :soak_due, %{}, input.arguments, context.actor)
      end
    end

    action :forked_queue, :map do
      description "Tickets with more than one live claim, as compact rows."
      argument :limit, :integer, allow_nil?: true, constraints: [min: 1]
      argument :offset, :integer, allow_nil?: true, constraints: [min: 0]

      run fn input, context ->
        SummaryPage.page(__MODULE__, :forked, %{}, input.arguments, context.actor)
      end
    end

    action :find, :map do
      description "Faceted/free-text search as compact rows."
      argument :query, :string, allow_nil?: true
      argument :status, :atom, allow_nil?: true, constraints: [one_of: @all_statuses]
      argument :project, :string, allow_nil?: true
      argument :family, :string, allow_nil?: true
      argument :mission_group, :string, allow_nil?: true
      argument :limit, :integer, allow_nil?: true, constraints: [min: 1]
      argument :offset, :integer, allow_nil?: true, constraints: [min: 0]

      argument :assignee, :string do
        allow_nil? true
        description ~s(Optional: "me", an e-mail address, or "none" for unassigned tickets.)
      end

      run fn input, context ->
        facets =
          input.arguments
          |> Map.take([:query, :status, :project, :family, :mission_group])
          |> Map.merge(InboxTools.assignee_facet(input.arguments[:assignee], context.actor))

        SummaryPage.page(__MODULE__, :search, facets, input.arguments, context.actor)
      end
    end

    # --- Inbox tools (B-5424). Generic actions so the answer is the compact
    # row; each calls the resource action as the caller (InboxTools), so the
    # assignment and submit policies decide.
    action :my_inbox, :map do
      description "Tickets assigned to the caller, plus the questions waiting for them."
      argument :agent, :string, allow_nil?: true
      argument :state, :atom, allow_nil?: true, constraints: [one_of: [:pending, :accepted]]
      argument :project, :string, allow_nil?: true
      argument :limit, :integer, allow_nil?: true, constraints: [min: 1]
      argument :offset, :integer, allow_nil?: true, constraints: [min: 0]
      run fn input, context -> InboxTools.my_inbox(input.arguments, context.actor) end
    end

    action :my_sent, :map do
      description "Open tickets the caller requested."
      argument :limit, :integer, allow_nil?: true, constraints: [min: 1]
      argument :offset, :integer, allow_nil?: true, constraints: [min: 0]
      run fn input, context -> InboxTools.my_sent(input.arguments, context.actor) end
    end

    action :unowned_queue, :map do
      description "Open tickets that were declined, or are unassigned and need triage (admin)."
      argument :limit, :integer, allow_nil?: true, constraints: [min: 1]
      argument :offset, :integer, allow_nil?: true, constraints: [min: 0]
      run fn input, context -> InboxTools.unowned(input.arguments, context.actor) end
    end

    action :send_ticket, :map do
      description "Send a ticket to a mission."
      argument :title, :string, allow_nil?: false
      argument :body, :string, allow_nil?: true
      argument :project, :string, allow_nil?: false
      argument :to, :string, allow_nil?: true
      argument :to_agent, :string, allow_nil?: true
      run fn input, context -> InboxTools.send_ticket(input.arguments, context.actor) end
    end

    action :assign_ticket, :map do
      description "Assign a ticket, by its B-NNN number."
      argument :number, :string, allow_nil?: false
      argument :to, :string, allow_nil?: false
      argument :to_agent, :string, allow_nil?: true
      argument :note, :string, allow_nil?: true
      run fn input, context -> InboxTools.assign(input.arguments, context.actor) end
    end

    action :unassign_ticket, :map do
      description "Clear a ticket's assignment, by its B-NNN number."
      argument :number, :string, allow_nil?: false
      argument :note, :string, allow_nil?: true
      run fn input, context -> InboxTools.unassign(input.arguments, context.actor) end
    end

    action :accept_ticket, :map do
      description "Accept a ticket assigned to the caller."
      argument :number, :string, allow_nil?: false
      argument :impact, :integer, allow_nil?: true, constraints: [min: 1, max: 5]
      argument :complexity, :integer, allow_nil?: true, constraints: [min: 1, max: 5]
      run fn input, context -> InboxTools.accept(input.arguments, context.actor) end
    end

    action :decline_ticket, :map do
      description "Decline a ticket assigned to the caller, with a reason."
      argument :number, :string, allow_nil?: false
      argument :reason, :string, allow_nil?: false
      run fn input, context -> InboxTools.decline(input.arguments, context.actor) end
    end

    action :withdraw_ticket, :map do
      description "Withdraw a ticket the caller sent, while it still needs triage."
      argument :number, :string, allow_nil?: false
      argument :reason, :string, allow_nil?: true
      run fn input, context -> InboxTools.withdraw(input.arguments, context.actor) end
    end

    action :assignees, :map do
      description "Who the caller may assign a ticket of a mission to."
      argument :project, :string, allow_nil?: false
      run fn input, context -> InboxTools.assignees(input.arguments, context.actor) end
    end

    action :set_mission_ticket_owner, :map do
      description "Set or clear a mission's ticket owner (admin)."
      argument :project, :string, allow_nil?: false
      argument :email, :string, allow_nil?: true
      run fn input, context -> InboxTools.set_ticket_owner(input.arguments, context.actor) end
    end

    create :create do
      primary? true

      accept [
        :number,
        :slug,
        :title,
        :impact,
        :complexity,
        :status,
        :source,
        :dependencies,
        :superseded_by,
        :repo,
        :family,
        :body,
        :code_reality
      ]

      # B-802: `number` is optional AS INPUT — omit it and the server allocates
      # the next one. The attribute stays `allow_nil? false` (and NOT NULL in
      # the database); only the input may leave it out, and `AllocateNumber`
      # fills it before the insert.
      #
      # This is what makes it optional in the generated MCP tool schema too,
      # which is the whole point: callers were guessing, and the documented way
      # to guess could not see the real maximum (see NumberAllocator).
      allow_nil_input [:number]

      argument :project_slugs, {:array, :string} do
        description "Required: the slug of each mission this ticket is about, at least one. A ticket with no mission would be readable by every signed-in user."
      end

      validate NoSecrets
      # B-5431: a new ticket names a mission. Existing tickets are untouched.
      validate {RequireMission, on: :create}

      # B-5396: a number typed by a person must be a ticket number. The
      # import path (:upsert) is left as it is.
      validate match(:number, ~r/\AB-\d+\z/),
        where: [present(:number)],
        message: "must look like B-123"

      change AllocateNumber
      change StampCodeReality
      change ManageProjectMembership
      change {LogBacklogActivity, action: :filed}

      # B-5422: who asked. A system write (no actor) has no requester.
      change fn changeset, context ->
        case context.actor do
          %{id: id} when is_binary(id) ->
            Ash.Changeset.force_change_attribute(changeset, :requester_id, id)

          _ ->
            changeset
        end
      end
    end

    # B-5423: a member of a mission sends a ticket to it. The caller gives a
    # title, a body, one mission and optionally an assignee; the server sets
    # the rest (SubmitTicket). Scores, status, family, repo and number are not
    # inputs.
    create :submit do
      accept [:title, :body]

      argument :project, :string do
        allow_nil? false

        description "The mission the ticket is for (its slug). You must be a member of it, more than a viewer."
      end

      argument :to, :string do
        description ~s(Optional assignee: an e-mail address or "me". Default: the mission's ticket owner.)
      end

      argument :to_agent, :string do
        constraints max_length: 100
        description "Optional agent name when the ticket is for one agent of the assignee."
      end

      validate NoSecrets
      change AllocateNumber
      change {LogBacklogActivity, action: :filed}
      change SubmitTicket
    end

    update :update do
      primary? true
      require_atomic? false

      accept [
        :slug,
        :title,
        :impact,
        :complexity,
        :status,
        :source,
        :dependencies,
        :superseded_by,
        :repo,
        :family,
        :body,
        :code_reality,
        # B-835: correctable here too, so fixing a soak date does not require the
        # full :soak action (which demands a summary). ValidateSoakWindow runs on
        # this path as well — a guard only on the :soak action would be bypassed
        # by the generic update tool, which is the path an agent reaches for.
        :soak_until,
        :soak_rule
      ]

      argument :project_slugs, {:array, :string} do
        description "Replaces the ticket's missions. Leave it out to keep them. A ticket that has a mission keeps at least one."
      end

      validate NoSecrets
      validate {RequireMission, on: :update}
      validate {ValidateSoakWindow, []}
      change StampCodeReality
      change ManageProjectMembership
      change {LogBacklogActivity, action: :updated}
    end

    # --- Lifecycle (B-288): status transitions that write the audit trail.
    # `ship` requires the shipped-log narrative — the institutional-knowledge
    # step the file-based `backlog` skill enforced by hand.
    update :ship do
      require_atomic? false
      argument :summary, :string, allow_nil?: false
      change set_attribute(:status, :shipped)
      change {LogBacklogActivity, action: :shipped}
    end

    # Superseded stays in the active queue (status filter) until its superseder
    # ships — mirrors the skill's supersede rule.
    update :supersede do
      require_atomic? false
      argument :superseded_by, :string, allow_nil?: false
      argument :summary, :string
      change set_attribute(:status, :superseded)
      change set_attribute(:superseded_by, arg(:superseded_by))
      change {LogBacklogActivity, action: :superseded}
    end

    update :defer do
      require_atomic? false
      argument :summary, :string
      change set_attribute(:status, :deferred)
      change {LogBacklogActivity, action: :deferred}
    end

    # "Code complete on some checkout, not yet deployed." Normally called
    # through `BacklogClaim.mark_implemented`, which pairs the status flip with
    # the claim that says WHOSE checkout — the status alone never could.
    update :mark_implemented_local do
      require_atomic? false
      argument :summary, :string
      change set_attribute(:status, :implemented_local)
      change {LogBacklogActivity, action: :implemented_local}
    end

    # B-835: deployed, observing, not yet trusted.
    #
    # `soak_until` is when the DECISION becomes possible, not when anything
    # flips. Nothing in this codebase graduates on a date: `soak_due` surfaces
    # what has reached its window so a human can look at what it observed and
    # decide. Auto-graduating would promote an unexamined rule to paging, which
    # is worse than a late graduation.
    update :soak do
      require_atomic? false
      argument :summary, :string, allow_nil?: false
      argument :soak_until, :utc_datetime
      argument :soak_rule, :string

      change set_attribute(:status, :soak)
      change set_attribute(:soak_until, arg(:soak_until))
      change set_attribute(:soak_rule, arg(:soak_rule))
      change {LogBacklogActivity, action: :soaking}

      validate {ValidateSoakWindow, []}
    end

    update :reopen do
      require_atomic? false
      argument :summary, :string
      change set_attribute(:status, :open)
      change {LogBacklogActivity, action: :reopened}
    end

    # Pure audit note, no status change.
    update :comment do
      require_atomic? false
      argument :summary, :string, allow_nil?: false
      change {LogBacklogActivity, action: :commented}
    end

    # B-78: a comment a signed-in person writes on the ticket page, optionally
    # asking another person for an answer. Never expose this as an MCP tool: an
    # agent works with its owner's key, and a comment written here is what
    # answers a question to the owner (`BacklogActivity :waiting_for_me`).
    update :comment_from_page do
      require_atomic? false
      argument :comment, :string, allow_nil?: false, constraints: [max_length: 10_000]
      argument :ask_user_id, :uuid
      validate {NoSecrets, arguments: [:comment]}
      validate AskablePerson
      change WritePageComment
    end

    # --- Assignment (B-5422): who is asked to do it. Advisory, like a claim:
    # it never stops anyone else from claiming the ticket. None of these
    # fields is accepted by :create or :update.
    update :assign do
      require_atomic? false

      argument :to, :string do
        allow_nil? false

        description ~s(The assignee: the e-mail address of an active user who can read the ticket, or "me".)
      end

      argument :to_agent, :string do
        constraints max_length: 100

        description "Optional agent name (the name claims use) when the ticket is for one agent of that user."
      end

      argument :note, :string, constraints: [max_length: 10_000]
      validate {NoSecrets, arguments: [:note]}
      change {AssignmentStep, step: :assign}
    end

    update :unassign do
      require_atomic? false
      argument :note, :string, constraints: [max_length: 10_000]
      validate {NoSecrets, arguments: [:note]}
      change {AssignmentStep, step: :unassign}
    end

    # Internal: assign by user id. Called by SubmitTicket (the named assignee
    # or the mission's ticket owner); never an MCP tool.
    update :assign_to_user do
      require_atomic? false
      argument :user_id, :uuid, public?: false
      argument :to_agent, :string, public?: false
      argument :via, :string, public?: false
      change {AssignmentStep, step: :assign, by: :id}
    end

    # B-5423: an admin triages a ticket nobody accepted.
    update :triage do
      require_atomic? false
      argument :impact, :integer, constraints: [min: 1, max: 5]
      argument :complexity, :integer, constraints: [min: 1, max: 5]
      change set_attribute(:needs_triage, false)
      change set_attribute(:impact, arg(:impact)), where: [present(:impact)]
      change set_attribute(:complexity, arg(:complexity)), where: [present(:complexity)]
      change {LogBacklogActivity, action: :updated}
    end

    # B-5423: the requester takes a ticket back while nobody has triaged it.
    # No new status: it becomes `deferred`, and the trail says who withdrew.
    update :withdraw do
      require_atomic? false
      argument :reason, :string, constraints: [max_length: 10_000]
      validate {NoSecrets, arguments: [:reason]}

      validate attribute_equals(:needs_triage, true),
        message: "This ticket has been triaged and can no longer be withdrawn. Ask the assignee or an admin."

      change {AssignmentStep, step: :withdraw}
    end

    # Accepting is also triage: it clears `needs_triage`, and the scores can
    # be set in the same call.
    update :accept_assignment do
      require_atomic? false
      argument :impact, :integer, constraints: [min: 1, max: 5]
      argument :complexity, :integer, constraints: [min: 1, max: 5]
      # Set only by BacklogClaim: a claim accepts but triages nothing.
      argument :keep_triage, :boolean, public?: false
      change {AssignmentStep, step: :accept}
    end

    # The assignee stays on the ticket so the requester's Sent list says who
    # declined; `:inbox` leaves declined tickets out.
    update :decline_assignment do
      require_atomic? false
      argument :reason, :string, allow_nil?: false, constraints: [max_length: 10_000]
      validate {NoSecrets, arguments: [:reason]}
      change {AssignmentStep, step: :decline}
    end

    # B-4730: internal stamp written by TicketSyncWorker after a provider
    # push. Not in any MCP tool's accept list — agents cannot forge
    # external refs; the worker calls with authorize?: false.
    update :apply_ticket_sync do
      require_atomic? false

      accept [
        :ticket_provider,
        :external_key,
        :external_url,
        :provider_status,
        :sync_state,
        :last_sync_error,
        :provider_updated_at
      ]
    end

    # B-4730: internal inbound refresh (webhook/poll). Title/body +
    # provider state only — internal status is never auto-flipped.
    update :apply_inbound do
      require_atomic? false
      accept [:title, :body, :provider_status, :provider_updated_at]
    end

    # Idempotent import path (B-287): upsert on the human key so re-running the
    # importer is a no-op rather than a duplicate-key error.
    create :upsert do
      upsert? true
      upsert_identity :unique_number
      # Explicit list (not :replace_all) so the PK + number survive a conflict.
      upsert_fields [
        :slug,
        :title,
        :impact,
        :complexity,
        :status,
        :source,
        :dependencies,
        :superseded_by,
        :repo,
        :family,
        :body,
        # B-747: the stamp must be in upsert_fields too, or a conflicting
        # upsert would write a new code_reality while leaving the old date —
        # a fresh claim wearing a stale timestamp, which is worse than none.
        :code_reality,
        :code_reality_checked_at
      ]

      accept [
        :number,
        :slug,
        :title,
        :impact,
        :complexity,
        :status,
        :source,
        :dependencies,
        :superseded_by,
        :repo,
        :family,
        :body,
        :code_reality
      ]

      argument :project_slugs, {:array, :string}
      change StampCodeReality
      change ManageProjectMembership
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    # B-5423: staff (admin, user, agent key) read every ticket. A mission user
    # reads a ticket that has no mission, or is linked to a mission they are a
    # member of (owner decision 2026-12-27); a ticket linked only to other
    # missions is hidden. The same rule is on BacklogActivity and BacklogClaim.
    policy action_type(:read) do
      authorize_if OpsCenter.Access.Checks.BacklogStaff
      authorize_if expr(not exists(projects, true))
      authorize_if expr(exists(projects.memberships, user_id == ^actor(:id)))
      # ...and what they asked for or are asked to do, even after a
      # membership ends.
      authorize_if expr(requester_id == ^actor(:id))
      authorize_if expr(assignee_id == ^actor(:id))
    end

    # B-5424: the two admin-only tools among the inbox actions. The others
    # are open to any key; the action they call decides.
    policy action([:unowned_queue, :set_mission_ticket_owner]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    # Decision #3/#4: only admins write. Enforced on the action, so a
    # user/mission_user MCP key (B-291) is rejected here, not merely unlisted.
    policy action_type(:destroy) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action_type(:create) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if action(:submit)
    end

    # B-5423: sending a ticket to a mission is for its members (not viewers)
    # and for fleet operators.
    policy action(:submit) do
      authorize_if OpsCenter.Access.Checks.MissionContributor
    end

    # Every applicable policy must pass: the assignment actions get through
    # here and are decided by their own policies below.
    policy action_type(:update) do
      authorize_if actor_attribute_equals(:platform_role, :admin)

      authorize_if action([
                     :assign,
                     :unassign,
                     :accept_assignment,
                     :decline_assignment,
                     :comment,
                     :comment_from_page,
                     :withdraw
                   ])
    end

    # B-5423: the requester may add to their own ticket. B-5425: on the
    # ticket page too (the page offers "ask a person" to admins only).
    policy action([:comment, :comment_from_page]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if expr(requester_id == ^actor(:id))
    end

    # Only the requester withdraws; an admin defers or supersedes instead.
    policy action(:withdraw) do
      authorize_if expr(requester_id == ^actor(:id))
    end

    # B-5422: an admin, the requester (their own ticket) or the current
    # assignee (handing it on). The caller reached the ticket through the read
    # policy, and the assignee must be able to read it too (AssignmentStep).
    policy action([:assign, :unassign]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if expr(requester_id == ^actor(:id))
      authorize_if expr(assignee_id == ^actor(:id))
    end

    # Only the assignee answers an assignment, not even an admin.
    policy action([:accept_assignment, :decline_assignment]) do
      authorize_if expr(assignee_id == ^actor(:id))
    end
  end

  # B-294: every backlog write (create/upsert + update/lifecycle, including MCP
  # writes) enqueues a live Recollect re-ingest. `on: [:create, :update]` spans
  # the whole write surface, so importing also populates memory.
  changes do
    change EnqueueMemorySync, on: [:create, :update]
    # B-4730: every write also pushes to the ticketing provider (async;
    # the worker no-ops quickly for :local installs).
    change EnqueueTicketSync, on: [:create, :update]
  end

  attributes do
    uuid_primary_key :id

    # Human key, e.g. "B-287". Unique across the whole queue + history.
    attribute :number, :string do
      allow_nil? false
      public? true
    end

    attribute :slug, :string do
      public? true
    end

    attribute :title, :string do
      allow_nil? false
      public? true
    end

    attribute :impact, :integer do
      constraints min: 1, max: 5
      public? true
    end

    attribute :complexity, :integer do
      constraints min: 1, max: 5
      public? true
    end

    attribute :status, :atom do
      constraints one_of: @all_statuses
      default :open
      allow_nil? false
      public? true
    end

    # B-835: when the soak window ends — i.e. the earliest date the graduation
    # DECISION can be made. Not when it graduates: nothing here flips a flag on a
    # date. A soak ends when someone reads what it observed and decides;
    # auto-graduating would ship an unexamined rule, which is worse than a late
    # one. `soak_due` lists what has reached its date so the decision can happen
    # at all, which is the part that was missing.
    #
    # Nullable: an open-ended soak ("watch it for a while") is expressible, it
    # just will not appear in `soak_due` and needs a human to remember it.
    attribute :soak_until, :utc_datetime do
      public? true
    end

    # B-835: WHAT is soaking, as a machine-checkable reference.
    #
    # For an alert rule this is the module name, e.g.
    # "OpsCenter.Monitoring.Rules.MeiliActivationLag", whose `shadow_until/0` is
    # the authoritative date — `ValidateSoakWindow` then refuses a `soak_until`
    # that disagrees with it. Two copies of a date with nothing comparing them is
    # exactly how `build_server: "server6"` survived nine days past the role
    # moving to a build host (B-664/B-833); this closes that shape by construction
    # rather than by discipline.
    #
    # For a converger or mode flag it is the config key or module being watched
    # (e.g. "config :ops_center, :reconciler_mode"). Those carry no
    # `shadow_until/0`, so the validation skips them — the field is still worth
    # setting, because it answers "graduate WHAT?" without reading the body.
    attribute :soak_rule, :string do
      public? true
    end

    attribute :source, :string do
      public? true
    end

    # Raw "B-MMM" strings — graph resolution is the UI/query's job, not a FK.
    attribute :dependencies, {:array, :string} do
      default []
      public? true
    end

    attribute :superseded_by, :string do
      public? true
    end

    attribute :repo, :string do
      default "ops_center"
      public? true
    end

    # Epic/scoping-project grouping (e.g. "planning-store",
    # "meili-sharded-serving") — the index `**[family]**` tags. Distinct from
    # product membership (the `projects` relationship, B-298).
    attribute :family, :string do
      public? true
    end

    # Full markdown body below the header block.
    attribute :body, :string do
      public? true
    end

    # B-747: the second dimension. `body`/`source` record what was OBSERVED —
    # the symptom, the incident, the measurement. This records what the CODE
    # actually does today about it.
    #
    # Why it exists: on 2026-07-27 a single sweep found four tickets scoped as
    # "build X" that were really "connect the X that already exists" —
    # B-732 (GitHubHeadPoller had detected lost webhooks since B-064; it only
    # logged), B-734 ("ops_center has no control-plane pool" — B-011 built one),
    # B-733 (the build_in_flight guard existed but was computed only on the
    # `:down` path), and B-607 (a whole verdict epic, built and soaking, nearly
    # rebuilt). Each was written from an incident's symptoms without reading the
    # code path, and each would have produced a duplicate system.
    #
    # An observation is durable — "heartbeats stopped for 8 minutes on
    # 2026-07-26" stays true forever. A code-reality claim is PERISHABLE: it can
    # be wrong when written and decays as the code moves. Hence the companion
    # timestamp — a claim with no date is not evidence.
    #
    # Content that earns its keep: the modules/paths actually read, what already
    # exists, and — the part that matters most — WHY the existing mechanism does
    # not already cover this. "No such module" is a fine answer; "did not look"
    # is not.
    attribute :code_reality, :string do
      description """
      What the code does TODAY about this ticket, from reading it — not what the
      symptom implies. Name the paths/modules examined and why any existing
      mechanism does not already cover the case. Perishable: pair with
      code_reality_checked_at.
      """

      public? true
    end

    # B-4730: ticketing projection. The B-NNN alias above is always the
    # local canonical key; these columns mirror the external system of
    # record when a provider is configured (nil/local otherwise).
    # Written only by TicketSyncWorker via :apply_ticket_sync /
    # :apply_inbound — never agent-editable.
    attribute :ticket_provider, :atom do
      constraints one_of: [:local, :github, :jira, :none]
      public? true
      description "Resolved ticketing provider for this item (local = DB is the record)."
    end

    attribute :external_key, :string do
      public? true
      description ~s{Provider-native key, e.g. "owner/repo#123" (GitHub) or "ABC-456" (Jira).}
    end

    attribute :external_url, :string do
      public? true
    end

    attribute :provider_status, :string do
      public? true

      description "Provider's raw status/state string at last sync (informational; internal status is never auto-flipped from it)."
    end

    attribute :sync_state, :atom do
      constraints one_of: [:pending, :synced, :failed, :local]
      default :local
      allow_nil? false
      public? true
    end

    # Private on purpose: may embed provider error payloads.
    attribute :last_sync_error, :string

    attribute :provider_updated_at, :utc_datetime do
      public? true
    end

    # --- B-5422: three facts, never merged. The requester is who asked
    # (permanent), the assignee is who is asked to do it (until changed), and a
    # claim (BacklogClaim) is who is working on it now. Only user ids are
    # stored, never an e-mail address; labels are resolved at read time. No
    # foreign key, like BacklogActivity.actor_id: these are attribution.
    attribute :requester_id, :uuid do
      public? true
      description "The user who asked for this ticket. Stamped from the caller on create."
    end

    attribute :assignee_id, :uuid do
      public? true

      description "The user asked to do this ticket. Advisory: anyone allowed to work may still claim it."
    end

    attribute :assignee_agent, :string do
      public? true

      description "When set, the assignment is for this one agent of the assignee (the agent name claims use)."
    end

    attribute :assignment_state, :atom do
      constraints one_of: [:pending, :accepted, :declined]
      public? true
      description "nil when unassigned. A claim by the assignee accepts."
    end

    attribute :assigned_at, :utc_datetime_usec do
      public? true
    end

    attribute :assigned_by_id, :uuid do
      public? true
    end

    # A boolean, not a status: status is the delivery lifecycle, and a ticket
    # can wait for triage in any open status. Set by :submit (B-5423), cleared
    # by accepting.
    attribute :needs_triage, :boolean do
      default false
      allow_nil? false
      public? true
    end

    attribute :code_reality_checked_at, :utc_datetime_usec do
      description """
      When code_reality was last verified against the code. A code-reality claim
      without a date is an assertion, not evidence — and one that is months old
      should be re-read before it is acted on.
      """

      public? true
    end

    timestamps()
  end

  relationships do
    has_many :activities, BacklogActivity do
      destination_attribute :backlog_item_id
      sort inserted_at: :desc
    end

    # B-799: the written record — every activity row somebody actually wrote
    # prose on: a `comment_backlog` note, the ship narrative, a supersede or
    # defer reason. Deliberately NOT the whole trail: claim/release rows are
    # lease bookkeeping that renews every few hours, and on a long-running
    # ticket they bury the two comments that matter. `:filed` / `:updated` carry
    # no summary and drop out on their own.
    has_many :comments, BacklogActivity do
      destination_attribute :backlog_item_id
      filter expr(not is_nil(summary) and action not in [:claimed, :released])
      sort inserted_at: :desc
    end

    # Who is working on this, from where (claims are advisory leases).
    has_many :claims, OpsCenter.Planning.BacklogClaim do
      destination_attribute :backlog_item_id
      sort renewed_at: :desc
    end

    # B-5422/B-5424: only to resolve a label (`requester_email`,
    # `assignee_email`). No foreign key, the user may be gone.
    belongs_to :requester, User do
      define_attribute? false
      source_attribute :requester_id
    end

    belongs_to :assignee, User do
      define_attribute? false
      source_attribute :assignee_id
    end

    # B-5425: who assigned it, for the "who sent" column of the Inbox.
    belongs_to :assigned_by, User do
      define_attribute? false
      source_attribute :assigned_by_id
    end

    # Product membership (B-298): which fleet projects this ticket concerns.
    # Many-to-many so cross-project tickets carry several links.
    many_to_many :projects, OpsCenter.Domain.Project do
      through OpsCenter.Planning.BacklogItemProject
      source_attribute_on_join_resource :backlog_item_id
      destination_attribute_on_join_resource :project_id
    end
  end

  # `public? true` on all three is load-bearing, not decoration: Ash 3 defaults
  # aggregates to private, and a private aggregate is loaded but never
  # serialized — so over MCP the claim fields came back absent even though the
  # read action loaded them. The whole point is that a caller listing the queue
  # SEES who is on a ticket without asking twice.
  aggregates do
    # Live = not released/landed AND the lease has not expired, so a dead
    # agent's claim ages out of every one of these on its own — no reaper.
    count :live_claim_count, :claims do
      public? true
      filter expr(state in [:active, :implemented_local] and expires_at > now())
    end

    list :claimants, :claims, :claimant do
      public? true
      filter expr(state in [:active, :implemented_local] and expires_at > now())
    end

    # The answer to "who has implemented this locally?" — the undeployed code
    # is on these machines. Not lease-gated: an expired lease does not make the
    # code on that checkout disappear.
    list :implemented_local_claimants, :claims, :claimant do
      public? true
      filter expr(state == :implemented_local)
    end

    # B-799: "there is discussion on this ticket, go read it." Carried on every
    # listing so a queue scan shows where the conversation is without a second
    # call per row — the bodies themselves come from `get_backlog_item`
    # (`comments`) or the `backlog_activity` tool.
    count :comment_count, :comments do
      public? true
    end

    # B-5424: who asked and who is on it, readable. `authorize? false` for the
    # reason `BacklogActivity.actor_email` gives: a mission user may read only
    # their own User row, and whoever may read a ticket may see its people.
    first :requester_email, :requester, :email do
      public? true
      authorize? false
    end

    first :assignee_email, :assignee, :email do
      public? true
      authorize? false
    end

    first :assigned_by_email, :assigned_by, :email do
      authorize? false
    end
  end

  identities do
    identity :unique_number, [:number]
  end
end
