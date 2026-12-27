defmodule OpsCenter.Planning do
  @moduledoc """
  Planning store (B-287 / project planning-store).

  Backlog items, incidents, and planning documents as first-class Ash data so
  they can be served read/write over the existing MCP endpoint to collaborators
  who do not have this repo checked out, and fed live into the in-cluster
  agent's Recollect memory.

  The database is the source of truth and the only tier: the markdown
  import/export round-trip (B-293) was deleted in B-4728. Read MCP tools
  landed in B-289 and role-gated write tools in B-291.
  """
  use Ash.Domain,
    otp_app: :ops_center,
    extensions: [AshAi]

  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogClaim
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.Document

  # Claim + discussion visibility, loaded into every backlog read tool's
  # response. `comment_count` (B-799) is the signal that a ticket has notes
  # worth fetching — a listing that shows 0 vs 3 tells a reader where the
  # conversation is.
  @claim_fields [
    :live_claim_count,
    :claimants,
    :implemented_local_claimants,
    :comment_count,
    # B-5424: the people on the ticket, as labels.
    :requester_email,
    :assignee_email
  ]

  # Single-ticket lookup carries the notes themselves, with who wrote each one.
  @item_fields @claim_fields ++ [comments: [:actor_email]]

  # B-289: read-only planning tools, exposed on the existing /mcp route via
  # AgentPolicy.read_only_mcp_tools(). This is the visibility unlock for
  # collaborators (and their agents) who have no checkout of this repo.
  # Write tools (create/update/ship) land in B-291, role-gated by Ash policy.
  tools do
    # `load:` is what puts the claim aggregates in the RESPONSE — AshAi's
    # serializer emits public *attributes* by default and never aggregates
    # unless the tool loads them (verified the hard way: the fields were loaded
    # by the action and still absent from the payload).
    tool :list_backlog, BacklogItem, :queue,
      description:
        ~s|List the active backlog queue (open/design/partial/deferred/superseded) as COMPACT rows, sorted by leverage: impact desc, then complexity asc. Returns {rows, returned, total, truncated, next_offset, limit, offset} — check `truncated` and page with `offset`, because a default page is 50 of however many are open. Each row carries claimants + live_claim_count (who is working on it right now; >1 = forked), implemented_local_claimants (whose checkout holds undeployed code), comment_count, body_bytes (how much prose a get_backlog_item would return), and the people on it: requester, assignee, assignee_agent, assignment_state, needs_triage. Optional `assignee` facet: "me", an e-mail address, or "none". The body and code_reality are NOT here by design — fetch the ones you actually want with get_backlog_item.|

    tool :backlog_history, BacklogItem, :archive,
      description:
        "List shipped/archived backlog items as compact rows, newest first, with the same {rows, returned, total, truncated, next_offset} envelope as list_backlog. The shipped-log narrative is not a field on the item — it is the `:shipped` row of the activity trail; read it with `backlog_activity`."

    tool :get_backlog_item, BacklogItem, :by_number,
      load: @item_fields,
      description:
        "Look up a single backlog item by its B-NNN number: its full markdown body, `comments` (every note anyone wrote on the ticket — `comment_backlog` notes, the ship narrative, supersede/defer reasons — newest first, each with actor_email and inserted_at), who currently claims it (claimants / live_claim_count), and whose checkout holds it if implemented locally. For the FULL trail including claim/release bookkeeping, use `backlog_activity`."

    # B-799: the read side of `comment_backlog`. Until this existed, notes could
    # be written and never read back — get_backlog_item returned the body alone,
    # backlog_history is shipped items, and the trail was reachable only from a
    # checkout. A write-only comment surface is worse than none: people wrote
    # into it believing they were being heard.
    tool :backlog_activity, BacklogActivity, :for_number,
      load: [:actor_email],
      description:
        "Read the activity trail of one ticket by its B-NNN number — comments, the ship narrative, supersede/defer reasons, status flips, and claim/release bookkeeping — newest first, each with `actor_email` (who) and `inserted_at` (when). This is where `comment_backlog` notes land and how you read someone else's comments. Optional `action` facet to narrow to one verb: commented, shipped, superseded, deferred, reopened, filed, updated, claimed, released, implemented_local, assigned, unassigned, accepted, declined, withdrawn. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    tool :search_backlog, BacklogItem, :find,
      description:
        ~s|Search backlog items by free-text query (matches title/body/number, case-insensitive) plus optional status, project, family (epic), mission_group (product family, transitive via project membership) and assignee ("me", an e-mail address, or "none") filters. Returns compact rows in the same {rows, returned, total, truncated, next_offset} envelope as list_backlog — `total` is the real match count, so you can tell a narrow hit from a truncated flood. Fetch full bodies with get_backlog_item.|

    # B-291: write tools. Exposed on /mcp but role-gated by the BacklogItem Ash
    # policy (admin writes; user/mission_user get Forbidden). Enforcement is on
    # the action, not tool-list omission.
    tool :create_backlog_item, BacklogItem, :create,
      description: """
      File a new backlog ticket (admin only). Provide title, impact/complexity (1-5), project_slugs (REQUIRED: the slug of each mission the ticket is about, at least one, several allowed; a ticket with no mission is refused because it would be readable by every signed-in user) and optionally family.

      LEAVE `number` OUT and the server allocates the next B-NNN and returns it. Do not try to work out the next number yourself — `list_backlog` is leverage-sorted and paginated, so the highest number is usually not in it, and guessing either collides with an existing ticket or silently fills a historical gap. Pass `number` explicitly only when you are deliberately choosing one (an import or a backfill).

      A ticket carries TWO dimensions, and they answer different questions:

      * `body` / `source` — the OBSERVATION. What was seen: the symptom, the incident, the measurement. Durable; it stays true.
      * `code_reality` — what the CODE does about it TODAY, from reading it. Name the modules/paths you examined, what already exists, and why the existing mechanism does not already cover this case. Perishable.

      Fill `code_reality` before proposing a fix. On 2026-07-27 one sweep found four tickets scoped as "build X" that were really "connect the X that already exists": a lost-webhook detector that had run for weeks and only logged; a control-plane DB pool the ticket said did not exist; a builder guard computed on one code path but not the neighbouring one; and an entire self-heal epic, already built and soaking, nearly rebuilt from scratch. Every one was written from symptoms without reading the code path.

      "I read X and there is no such mechanism" is a complete and valuable answer. "I did not look" is not — say so plainly rather than leaving the field empty and implying you did.

      `code_reality_checked_at` is stamped automatically and is NOT accepted from you; state the claim and the clock is set. Re-stating it re-dates it.

      Read the filed ticket back with `get_backlog_item` — it returns the assigned number, the body, and any comments.
      """

    tool :update_backlog_item, BacklogItem, :update,
      identity: :unique_number,
      description: """
      Update a backlog ticket's fields (admin only). Verify with `get_backlog_item`.

      Writing `code_reality` re-stamps `code_reality_checked_at` automatically. Every other edit — retitling, status, appending to the body — deliberately leaves that date alone, because none of them mean anyone re-read the code, and refreshing it would make an old reading look current.

      If you acted on a ticket and found its premise wrong, correct `code_reality` rather than only the body: that is the field the next agent reads before deciding whether to build.
      """

    tool :ship_backlog_item, BacklogItem, :ship,
      identity: :unique_number,
      description:
        "Mark a ticket shipped (admin only). Requires a summary: the shipped-log narrative. The narrative lands on the activity trail — read it back with `backlog_activity`."

    tool :supersede_backlog_item, BacklogItem, :supersede,
      identity: :unique_number,
      description:
        "Supersede a ticket by another (admin only). Provide superseded_by (B-NNN). Verify with `get_backlog_item`; the reason lands on `backlog_activity`."

    tool :comment_backlog, BacklogItem, :comment,
      identity: :unique_number,
      description:
        "Append an audit note to a ticket without changing status (an admin, or the requester on their own ticket). Requires summary. Read notes back with `get_backlog_item` (`comments`) or `backlog_activity`."

    # Claims: who is working on what, from where. Unlike the admin-gated writes
    # above, these are open to ANY authenticated key (BacklogClaim policy) —
    # unattributed work is exactly what they close. A claim is an advisory
    # lease, never a lock: a second claimant succeeds and the ticket is reported
    # forked.
    tool :claim_backlog_item, BacklogClaim, :claim,
      description:
        "Claim a backlog ticket so other agents/humans can see you are working on it, attributed to {your MCP identity, agent, host}. Advisory lease (default 12 h, renew by re-claiming — idempotent per agent+host), NEVER refused: if someone else holds a live claim the call succeeds and returns forked=true plus the other claimants, so read the response before duplicating work. A claim by the ticket's assignee accepts a pending assignment (the response then carries assignment_accepted=true). Args: number (B-NNN), agent, host (required); optional branch, workspace, note, lease_hours. See the live working set with `list_backlog_claims`."

    tool :release_backlog_item, BacklogClaim, :release,
      description:
        "Release your claim on a ticket (stopped work, handed over, or it landed). Identify it by number + agent + host. Does not change the ticket's status — it only takes you out of the working set. Optional summary is recorded on the audit trail. See the live working set with `list_backlog_claims`."

    tool :mark_backlog_implemented, BacklogClaim, :mark_implemented,
      description:
        "Report that a ticket's code is COMPLETE ON YOUR CHECKOUT but NOT YET DEPLOYED. Flips the ticket to status implemented_local and records which agent@host, branch, and commit holds it — so the queue can answer 'who has implemented this locally?'. Args: number, agent, host (required); optional commit, branch, summary. See who holds undeployed code with `list_backlog_claims` (or `implemented_local_claimants` on any listing)."

    tool :soak_backlog_item, BacklogItem, :soak,
      identity: :unique_number,
      description:
        "Mark a ticket DEPLOYED AND OBSERVING, NOT YET TRUSTED (admin only). Use this — not `mark_backlog_implemented` — once the code is in production but is still shadow/dark: an alert rule inside its `shadow_until` window, or a converger still `:shadow` rather than `:authoritative`. `implemented_local` means the opposite (code on a checkout, owed a DEPLOY). Requires summary. Optional `soak_until` (when the graduation DECISION becomes possible — nothing auto-flips on that date) and `soak_rule` (what is being watched: an alert-rule module like \"OpsCenter.Monitoring.Rules.MeiliActivationLag\", or a config key for a converger). If `soak_rule` names a rule module, `soak_until` MUST equal its `shadow_until/0` or the write is refused — two copies of a date that can disagree is how staleness hides. List them with `list_soaking`, and see what is ready with `list_graduation_ready`."

    tool :list_soaking, BacklogItem, :soak_queue,
      description:
        "List tickets currently soaking — deployed, observing, not yet trusted — soonest graduation first, as compact rows. Each carries `soak_until` (when the decision becomes possible) and `soak_rule` (what is being watched). Use `list_graduation_ready` for the subset whose window has already elapsed."

    tool :list_graduation_ready, BacklogItem, :graduation_queue,
      description:
        "List soaking tickets whose window has ELAPSED — the ones ready for a graduation decision now. READ-ONLY: nothing here graduates anything, because a soak ends when a human reads what it observed and decides; auto-promoting an unexamined rule to paging is worse than a late graduation. For each, check what the rule actually did during the window, then either flip its `shadow_until` / mode flag and `ship_backlog_item`, or extend the soak with `soak_backlog_item`. Open-ended soaks (no `soak_until`) never appear here by design."

    tool :list_forked_backlog, BacklogItem, :forked_queue,
      description:
        "List FORKED tickets — backlog items with more than one live claim, i.e. two agents or two checkouts working the same ticket. Claims are advisory and never refused, so this (and `claimants` on any ticket) is how duplicated effort becomes visible."

    tool :list_backlog_claims, BacklogClaim, :live,
      load: [:item_number, :item_title, :item_status],
      description:
        "List LIVE backlog claims — who is currently working on which ticket, from which host, since when, and on what branch. Optional number / agent / host filters. Expired leases are omitted, so this is the real working set; two claims on one number means the ticket is forked. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    # --- Inbox (B-5424): who asked, who is asked to do it. Assignment is
    # advisory like a claim and never blocks anyone. Every tool answers with
    # the compact row of list_backlog (never the body), which carries
    # requester, assignee, assignee_agent, assignment_state and needs_triage.
    tool :my_inbox, BacklogItem, :my_inbox,
      description:
        "What is waiting for YOU (any key). Returns the list_backlog envelope {rows, returned, total, truncated, next_offset} of open tickets assigned to you and not declined, newest assignment first, plus `questions` (questions asked of you on a ticket comment: number, title, question, asked_by, asked_at; they are answered on the ticket page, not here) and `counts` {questions, pending, total}. A row with question_waiting=true also has a question for you. Optional `agent`: an agent name, returns tickets addressed to that agent plus those addressed to you with no agent. Optional `state` (pending, accepted) and `project` (mission slug). An agent calls this at session start with its agent name, then `claim_backlog_item` on what it takes: a claim by the assignee accepts. Answer with `accept_assignment` or `decline_assignment`."

    tool :my_sent, BacklogItem, :my_sent,
      description:
        "Open tickets YOU requested (any key), newest first, in the list_backlog envelope. Each row carries `assignee`, `assignee_agent` and `assignment_state` (pending, accepted, declined, or null when nobody is assigned), so this is where you see that a ticket you sent was declined. Tickets you sent with `send_ticket` or filed with `create_backlog_item` both appear."

    tool :send_ticket, BacklogItem, :send_ticket,
      description:
        "Send a ticket to a mission. For members of that mission (owner, admin or member; a viewer cannot) and for fleet operators. Args: title, project (the mission slug), optional body, optional `to` (an e-mail address or \"me\") and `to_agent`. The server sets everything else: the B-NNN number, you as requester, status open, impact 3 and complexity 3, needs_triage. Without `to` the ticket goes to the mission's ticket owner if one is set, otherwise it is unassigned and waits for an admin. Limited to 30 per hour. Returns the new ticket's compact row with its number; find it again with `my_sent`, see who you can send to with `list_assignees`."

    tool :assign_backlog_item, BacklogItem, :assign_ticket,
      description:
        "Assign a ticket to a person, or hand it on. For an admin, the ticket's requester, or its current assignee. Args: number (B-NNN), `to` (an e-mail address or \"me\"), optional `to_agent` (an agent name, when it is for one agent of that person), optional note. The assignee must be an active user who can read the ticket; anyone else is refused with one message. Assigning to yourself is accepted at once. Advisory: it never stops anyone from claiming. Returns the compact row; the assignee finds it with `my_inbox`, and the step is on `backlog_activity` (assigned)."

    tool :unassign_backlog_item, BacklogItem, :unassign_ticket,
      description:
        "Clear a ticket's assignment. For an admin, the ticket's requester, or its current assignee. Args: number (B-NNN), optional note. Returns the compact row with assignee null; the step is on `backlog_activity` (unassigned)."

    tool :accept_assignment, BacklogItem, :accept_ticket,
      description:
        "Accept a ticket assigned to YOU (only the assignee, not even an admin). Args: number (B-NNN), optional impact and complexity (1-5) to triage it in the same call. Clears needs_triage. `claim_backlog_item` by the assignee accepts too, so call this only to accept without claiming or to set the scores. Returns the compact row; it stays in `my_inbox` as accepted until the ticket closes."

    tool :decline_assignment, BacklogItem, :decline_ticket,
      description:
        "Decline a ticket assigned to YOU (only the assignee). Args: number (B-NNN), reason (required). The ticket leaves `my_inbox`; the requester sees it declined under `my_sent`, admins under `list_unowned_backlog`, and the reason is on `backlog_activity` (declined). Returns the compact row."

    tool :withdraw_ticket, BacklogItem, :withdraw_ticket,
      description:
        "Take back a ticket YOU sent (only the requester), while it still needs triage. Args: number (B-NNN), optional reason. The ticket becomes deferred and unassigned, with a withdrawn row on `backlog_activity`. Once triaged it can no longer be withdrawn. Returns the compact row."

    tool :list_assignees, BacklogItem, :assignees,
      description:
        "Who you may assign a ticket of a mission to (any key that can see the mission). Arg: project (mission slug). Returns {project, people}: the active members of that mission and the platform admins, each with label (e-mail), role (owner, admin, member, viewer, or platform admin), agents (agent names they claimed with in the last 30 days, usable as `to_agent`) and ticket_owner (true for the mission's default assignee). Nobody outside the mission is listed. Use a label as `to` in `send_ticket` or `assign_backlog_item`."

    tool :list_unowned_backlog, BacklogItem, :unowned_queue,
      description:
        "Open tickets nobody owns (admin only), oldest first, in the list_backlog envelope: tickets whose assignee declined, and tickets that are unassigned and still need triage (sent with `send_ticket` to a mission with no ticket owner). Pick one up with `assign_backlog_item`, or `triage_backlog_item`."

    tool :triage_backlog_item, BacklogItem, :triage,
      identity: :unique_number,
      description:
        "Triage a ticket (admin only): clears needs_triage and optionally sets impact and complexity (1-5). For tickets on `list_unowned_backlog` that nobody accepted. Verify with `get_backlog_item`."

    tool :set_ticket_owner, BacklogItem, :set_mission_ticket_owner,
      description:
        "Set a mission's ticket owner (admin only): the default assignee of tickets sent to it with `send_ticket`. Args: project (mission slug), email (an active admin or platform user; omit to clear). Returns {project, ticket_owner}; `list_assignees` marks the owner with ticket_owner=true."

    # B-295: planning/operational documents (playbook, op-knowledge, decisions…).
    tool :list_documents, Document, :read,
      description:
        "List planning/operational documents (playbook, operational-knowledge, decision docs, runbooks, design). Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    tool :get_document, Document, :by_path,
      description: "Fetch one document by its repo-relative path, full markdown body."

    tool :search_documents, Document, :search,
      description:
        "Search documents by free-text query (title/body/path) plus an optional category facet. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    tool :update_document, Document, :update,
      description:
        "Edit a document's body/title (admin only). Snapshots the prior version and re-ingests into memory. Read it back with `get_document`."
  end

  resources do
    resource BacklogItem
    resource BacklogActivity
    resource BacklogClaim
    resource OpsCenter.Planning.BacklogItemProject
    resource Document
    resource OpsCenter.Planning.DocumentRevision
  end
end
