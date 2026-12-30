defmodule OpsCenter.Planning.BacklogClaim do
  @moduledoc """
  Who is working on a backlog ticket, from where, right now.

  The planning store could say what was owed and what had shipped, but not
  **who was on it** — so two agents (or an agent and a human) could pick the
  same top-of-queue ticket and do the work twice, and `:implemented_local`
  ("code complete, not deployed") named no host, no branch, and no author. A
  claim closes both gaps by making the working set a fact:

      claim = {backlog_item, agent, host} + {actor, workspace, branch, note}

  ## A claim is an advisory lease, not a lock

  Claiming NEVER refuses. A second claimant on a live ticket succeeds and the
  ticket is reported as **forked** — both claims stand, and the response names
  the other claimants so the caller can decide (coordinate, take the other
  half, or back off). This is deliberate: a lock that can refuse is a lock that
  can wedge the queue when the holder dies, and "visibility before action"
  (playbook principle 6) says surface the divergence rather than block on it.

  Leases expire (`expires_at`, default 12 h, renewable by re-claiming). A dead
  agent's claim ages out on its own; no reaper, no operator step. Re-claiming
  from the same `{agent, host}` is an idempotent renew (hard rule R6), so an
  agent may call `claim` at the top of every session without accumulating rows.

  ## Identity: `{agent, host}` is the unit of work, the actor is attribution

  Two agents on one laptop are two workspaces; the same agent on two hosts is
  two checkouts. Either can diverge, so `{backlog_item, agent, host}` is the
  natural key. `actor_id` / `actor_label` (the MCP API-key identity) ride along
  as attribution and survive key rotation because the label is denormalized at
  claim time.

  ## What `:implemented_local` means

  On the ticket, `:implemented_local` means "code complete, **not yet
  deployed**" — the status the backlog skill flags as owed a production deploy.
  It never said *whose* checkout held that code. `mark_implemented` answers it:
  the claim records the host, branch, and commit, and flips the ticket's status
  through `BacklogItem.mark_implemented_local/2`, so the ticket's
  `implemented_local_claimants` names the machine the undeployed code is on.

  Rows are mutable by their own claimant only in the sense that the lifecycle
  runs through the generic actions; the durable narrative stays in
  `BacklogActivity` (`:claimed` / `:released` / `:implemented_local` verbs),
  which is append-only.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Planning,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem

  require Ash.Query
  require Logger

  @states [:active, :implemented_local, :released, :landed]

  # Live = still holding the ticket. `:landed` and `:released` are terminal.
  @live_states [:active, :implemented_local]

  @default_lease_hours 12
  @max_lease_hours 168

  @doc "Claim states. `:active`/`:implemented_local` are live; the rest are terminal."
  def states, do: @states

  @doc "The states that still count as holding the ticket."
  def live_states, do: @live_states

  @doc "Default lease length in hours; renewable by re-claiming."
  def default_lease_hours, do: @default_lease_hours

  postgres do
    table "backlog_claims"
    repo OpsCenter.Repo

    references do
      reference :backlog_item, on_delete: :delete
    end
  end

  code_interface do
    define :list, action: :read
    define :live
    define :for_item, args: [:backlog_item_id]
  end

  actions do
    defaults [:read]

    read :for_item do
      argument :backlog_item_id, :uuid, allow_nil?: false
      filter expr(backlog_item_id == ^arg(:backlog_item_id))
      prepare build(sort: [renewed_at: :desc])
    end

    # The "who is working on what" surface. Live claims only — an expired lease
    # is not a claim, so a dead agent disappears from here with no cleanup step.
    read :live do
      argument :number, :string
      argument :agent, :string
      argument :host, :string

      filter expr(
               state in ^@live_states and expires_at > now() and
                 (is_nil(^arg(:number)) or exists(backlog_item, number == ^arg(:number))) and
                 (is_nil(^arg(:agent)) or agent == ^arg(:agent)) and
                 (is_nil(^arg(:host)) or host == ^arg(:host))
             )

      prepare build(sort: [renewed_at: :desc], load: [:item_number, :item_title, :item_status])
    end

    # --- Internal writes. The generic actions below are the public surface;
    # these run privileged after the generic action's actor_present gate.
    create :open do
      upsert? true
      upsert_identity :unique_claimant

      # Re-claiming the same {item, agent, host} renews in place (R6). `number`,
      # `agent`, `host` and `claimed_at` survive the conflict — first-claim time
      # is the interesting one, `renewed_at` carries liveness.
      upsert_fields [
        :actor_id,
        :actor_label,
        :workspace,
        :branch,
        :note,
        :state,
        :renewed_at,
        :expires_at,
        :released_at
      ]

      accept [
        :backlog_item_id,
        :actor_id,
        :actor_label,
        :agent,
        :host,
        :claimant,
        :workspace,
        :branch,
        :note,
        :state,
        :claimed_at,
        :renewed_at,
        :expires_at,
        :released_at
      ]
    end

    update :close do
      require_atomic? false
      accept [:note]
      change set_attribute(:state, :released)
      change set_attribute(:released_at, &DateTime.utc_now/0)
    end

    update :implement do
      require_atomic? false
      accept [:branch, :commit_sha, :note]
      change set_attribute(:state, :implemented_local)
      change set_attribute(:implemented_at, &DateTime.utc_now/0)
    end

    # --- Public (MCP) surface: generic actions returning a map, so the response
    # can carry the fork verdict rather than just the row that was written.
    action :claim, :map do
      description """
      Claim a backlog ticket so everyone else can see you are working on it,
      attributed to {your MCP identity, agent, host}. Advisory lease, never
      refused: if someone else already holds a live claim the call still
      succeeds but returns forked=true plus the other claimants — read that
      before doing the work. Re-claiming from the same agent+host renews the
      lease in place (idempotent). Returns {status, number, claimant, forked,
      other_claimants, expires_at}.
      """

      argument :number, :string do
        allow_nil? false
        description ~s(The ticket, e.g. "B-742".)
      end

      argument :agent, :string do
        allow_nil? false

        description ~s(Who is doing the work: "claude_code" | "codex" | "ops_agent" | "human", etc. With host it forms the claim's natural key.)
      end

      argument :host, :string do
        allow_nil? false

        description ~s{Where the work is happening — the machine holding the checkout (hostname), e.g. "dev-laptop" or "server4".}
      end

      argument :branch, :string do
        allow_nil? true
        description "Optional git branch the work is on."
      end

      argument :workspace, :string do
        allow_nil? true
        description "Optional checkout/worktree path, for when one host holds several."
      end

      argument :note, :string do
        allow_nil? true

        description "Optional short note on what you are doing (the part of the ticket you took, the approach)."
      end

      argument :lease_hours, :integer do
        allow_nil? true
        constraints min: 1, max: @max_lease_hours

        description "Lease length in hours (default #{@default_lease_hours}, max #{@max_lease_hours}). Re-claim to renew."
      end

      run fn input, context -> do_claim(input.arguments, context.actor) end
    end

    action :release, :map do
      description """
      Release your claim on a ticket — you stopped working on it, handed it
      over, or it landed. Identify the claim by {number, agent, host}. Releasing
      does not change the ticket's status; it only removes you from the working
      set. Returns {status, number, claimant, remaining_claimants}.
      """

      argument :number, :string, allow_nil?: false
      argument :agent, :string, allow_nil?: false
      argument :host, :string, allow_nil?: false

      argument :summary, :string do
        allow_nil? true

        description "Optional note recorded on the audit trail (why you dropped it, where you got to)."
      end

      run fn input, context -> do_release(input.arguments, context.actor) end
    end

    action :mark_implemented, :map do
      description """
      Report that the code for this ticket is COMPLETE ON YOUR CHECKOUT but NOT
      YET DEPLOYED. Flips the ticket to status implemented_local and records
      which host/branch/commit holds it, so the queue can answer "who has
      implemented this locally?" — the thing the bare status could never say.
      Identify the claim by {number, agent, host}; if you have no claim yet one
      is opened for you. Returns {status, number, claimant, commit, branch}.
      """

      argument :number, :string, allow_nil?: false
      argument :agent, :string, allow_nil?: false
      argument :host, :string, allow_nil?: false

      argument :commit, :string do
        allow_nil? true
        description "The commit SHA holding the work, if any."
      end

      argument :branch, :string do
        allow_nil? true
        description "The branch holding the work."
      end

      argument :summary, :string do
        allow_nil? true
        description "What was implemented, and what is still owed before it can deploy."
      end

      run fn input, context -> do_mark_implemented(input.arguments, context.actor) end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    # Reads mirror BacklogItem (B-5423). Seeing who is on a ticket is exactly as
    # sensitive as seeing the ticket: staff read every claim, a mission user
    # the claims on a ticket with no mission or of one of their missions.
    policy action_type(:read) do
      authorize_if OpsCenter.Access.Checks.BacklogStaff
      authorize_if expr(not exists(backlog_item.projects, true))
      authorize_if expr(exists(backlog_item.projects.memberships, user_id == ^actor(:id)))
      authorize_if expr(backlog_item.requester_id == ^actor(:id))
      authorize_if expr(backlog_item.assignee_id == ^actor(:id))
    end

    # Claiming is neither an infra mutation nor a ticket edit — it is a report
    # about the caller's own work. Any authenticated identity may do it (the
    # ops-agent key is deliberately non-admin), which is the whole point:
    # unattributed work is the failure mode we are closing. The writes below run
    # privileged inside the run functions.
    policy action_type(:action) do
      authorize_if actor_present()
    end

    # Direct CRUD stays admin-only; the generic actions are the way in.
    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :backlog_item_id, :uuid do
      allow_nil? false
      public? true
    end

    # The MCP identity behind the key (nullable: system/importer writes).
    attribute :actor_id, :uuid do
      public? true
    end

    # Denormalized at claim time so the trail survives key rotation / user delete.
    attribute :actor_label, :string do
      public? true
    end

    attribute :agent, :string do
      allow_nil? false
      public? true
      description ~s(Who: "claude_code" | "codex" | "ops_agent" | "human" | …)
    end

    attribute :host, :string do
      allow_nil? false
      public? true
      description "Where: the machine holding the checkout."
    end

    # "agent@host" — persisted (not calculated) so list aggregates on the ticket
    # can name the claimants without loading rows.
    attribute :claimant, :string do
      allow_nil? false
      public? true
    end

    attribute :workspace, :string do
      public? true
    end

    attribute :branch, :string do
      public? true
    end

    attribute :commit_sha, :string do
      public? true
    end

    attribute :note, :string do
      public? true
    end

    attribute :state, :atom do
      constraints one_of: @states
      default :active
      allow_nil? false
      public? true
    end

    attribute :claimed_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :renewed_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    # The lease. Past this, the claim is not live and the ticket looks free.
    attribute :expires_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :released_at, :utc_datetime_usec do
      public? true
    end

    attribute :implemented_at, :utc_datetime_usec do
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :backlog_item, BacklogItem do
      define_attribute? false
      source_attribute :backlog_item_id
    end
  end

  # Public for the same reason as BacklogItem's claim aggregates: Ash 3 keeps
  # aggregates private by default, and a claim listing that cannot say WHICH
  # ticket it is on is useless.
  aggregates do
    first :item_number, :backlog_item, :number do
      public? true
    end

    first :item_title, :backlog_item, :title do
      public? true
    end

    first :item_status, :backlog_item, :status do
      public? true
    end
  end

  identities do
    # One claim per {ticket, agent, host}: re-claiming renews, a different agent
    # or a different host is a genuinely different piece of work — a fork.
    identity :unique_claimant, [:backlog_item_id, :agent, :host]
  end

  # --- claim ------------------------------------------------------------------

  defp do_claim(args, actor) do
    with {:ok, item} <- fetch_item(args.number, actor),
         :ok <- refuse_if_shipped(item, "claim") do
      claimant = claimant_label(args.agent, args.host)
      existing = existing_claim(item.id, args.agent, args.host)
      others = other_live_claims(item.id, claimant)

      case upsert_claim(item, args, actor, existing) do
        {:ok, claim} ->
          log(item, actor, :claimed, args[:note], %{
            "claimant" => claimant,
            "forked" => others != [],
            "other_claimants" => Enum.map(others, & &1.claimant),
            "expires_at" => DateTime.to_iso8601(claim.expires_at)
          })

          {:ok,
           item
           |> claim_result(claim, others)
           |> put_accepted(accept_assignment(item, args.agent, actor))}

        {:error, error} ->
          {:error, tool_error("could not claim #{item.number}: #{describe(error)}")}
      end
    end
  end

  defp upsert_claim(item, args, actor, existing) do
    now = DateTime.utc_now()
    hours = args[:lease_hours] || @default_lease_hours

    __MODULE__
    |> Ash.Changeset.for_create(
      :open,
      %{
        backlog_item_id: item.id,
        actor_id: actor_id(actor),
        actor_label: actor_label(actor),
        agent: args.agent,
        host: args.host,
        claimant: claimant_label(args.agent, args.host),
        workspace: args[:workspace],
        branch: args[:branch],
        note: args[:note],
        # A renew must not demote a claim that already reported local code.
        state: renew_state(existing),
        claimed_at: (existing && existing.claimed_at) || now,
        renewed_at: now,
        expires_at: DateTime.shift(now, hour: hours),
        released_at: nil
      },
      authorize?: false
    )
    |> Ash.create()
  end

  # B-5422: a claim by the assignee is acceptance. Only a pending assignment,
  # and only from the named agent when the assignment names one. Never fails
  # the claim, and the response changes only when an assignment was accepted.
  defp accept_assignment(%{assignment_state: :pending, assignee_id: assignee_id} = item, agent, %{id: actor_id})
       when is_binary(assignee_id) and assignee_id == actor_id do
    if item.assignee_agent in [nil, agent] do
      case BacklogItem.accept_assignment(item, %{},
             actor: %{id: actor_id},
             authorize?: false,
             private_arguments: %{keep_triage: true}
           ) do
        {:ok, _} ->
          true

        {:error, reason} ->
          Logger.error("BacklogClaim: #{item.number} assignment not accepted: #{inspect(reason)}")
          false
      end
    else
      false
    end
  end

  defp accept_assignment(_item, _agent, _actor), do: false

  defp put_accepted(result, true), do: Map.put(result, "assignment_accepted", true)
  defp put_accepted(result, false), do: result

  defp renew_state(%{state: :implemented_local}), do: :implemented_local
  defp renew_state(_), do: :active

  defp claim_result(item, claim, others) do
    %{
      "status" => "ok",
      "number" => item.number,
      "title" => item.title,
      "backlog_status" => to_string(item.status),
      "claimant" => claim.claimant,
      "state" => to_string(claim.state),
      "expires_at" => DateTime.to_iso8601(claim.expires_at),
      "forked" => others != [],
      "other_claimants" => Enum.map(others, &describe_claim/1),
      "advice" => fork_advice(others)
    }
  end

  defp fork_advice([]), do: "You are the only live claimant."

  defp fork_advice(others) do
    "FORKED — #{length(others)} other live claim(s) on this ticket. " <>
      "The claim stands (claims are advisory, never refused), but check with the other claimant(s) " <>
      "before duplicating the work: " <> Enum.map_join(others, "; ", & &1.claimant) <> "."
  end

  # --- release ----------------------------------------------------------------

  defp do_release(args, actor) do
    with {:ok, item} <- fetch_item(args.number, actor),
         {:ok, claim} <- fetch_claim(item, args.agent, args.host) do
      case Ash.update(Ash.Changeset.for_update(claim, :close, %{}, authorize?: false)) do
        {:ok, released} ->
          remaining = other_live_claims(item.id, released.claimant)

          log(item, actor, :released, args[:summary], %{"claimant" => released.claimant})

          {:ok,
           %{
             "status" => "ok",
             "number" => item.number,
             "claimant" => released.claimant,
             "remaining_claimants" => Enum.map(remaining, & &1.claimant)
           }}

        {:error, error} ->
          {:error, tool_error("could not release #{item.number}: #{describe(error)}")}
      end
    end
  end

  # --- mark_implemented -------------------------------------------------------

  defp do_mark_implemented(args, actor) do
    with {:ok, item} <- fetch_item(args.number, actor),
         :ok <- refuse_if_shipped(item, "mark implemented"),
         :ok <- may_flip_status(item, actor),
         {:ok, claim} <- fetch_or_open_claim(item, args, actor) do
      attrs = %{branch: args[:branch] || claim.branch, commit_sha: args[:commit]}

      case Ash.update(Ash.Changeset.for_update(claim, :implement, attrs, authorize?: false)) do
        {:ok, implemented} ->
          # The ticket status is the queue-visible half; the claim is the
          # attribution half. Flip both, or "implemented_local" keeps meaning
          # "somebody, somewhere" — the gap this closes.
          {:ok, updated} = flip_item_status(item, actor, args[:summary], implemented)

          {:ok,
           %{
             "status" => "ok",
             "number" => item.number,
             "backlog_status" => to_string(updated.status),
             "claimant" => implemented.claimant,
             "branch" => implemented.branch,
             "commit" => implemented.commit_sha,
             "note" => "Ticket is code-complete on #{implemented.claimant} and OWED A DEPLOY."
           }}

        {:error, error} ->
          {:error, tool_error("could not mark #{item.number} implemented: #{describe(error)}")}
      end
    end
  end

  defp flip_item_status(item, actor, summary, claim) do
    summary = summary || "Code complete on #{claim.claimant}; not yet deployed."

    case BacklogItem.mark_implemented_local(item, %{summary: summary},
           actor: actor,
           authorize?: false
         ) do
      {:ok, updated} ->
        {:ok, updated}

      {:error, reason} ->
        # The claim is written and attributed either way; never fail the report
        # because the queue-status flip did not take. Surface it loudly.
        Logger.error("BacklogClaim: #{item.number} status flip to implemented_local failed: #{inspect(reason)}")

        {:ok, item}
    end
  end

  # --- shared helpers ---------------------------------------------------------

  # Staff (admin, user, agent key) fetch privileged: claims by them are never
  # refused. B-5423: for anyone else the BacklogItem read policy decides, so a
  # mission user reaches tickets with no mission and tickets of their
  # missions. A ticket they may not
  # read answers exactly like a number that does not exist; the response of a
  # claim carries the title, the status and the other claimants.
  defp fetch_item(number, actor) do
    opts =
      if OpsCenter.Access.backlog_staff?(actor), do: [authorize?: false], else: [actor: actor]

    BacklogItem
    |> Ash.Query.filter(number == ^number)
    |> Ash.Query.limit(1)
    |> Ash.read(opts)
    |> case do
      {:ok, [item | _]} -> {:ok, item}
      {:ok, []} -> {:error, tool_error("no backlog item #{number}")}
      {:error, error} -> {:error, tool_error("could not read #{number}: #{describe(error)}")}
    end
  end

  # mark_implemented flips the ticket's status, so it is a write. A mission
  # user reads tickets with no mission (B-5423) but may flip only a ticket of
  # one of their missions. Claiming and releasing are reports about the
  # caller's own work and follow the read rule.
  defp may_flip_status(item, actor) do
    if OpsCenter.Access.backlog_staff?(actor) or member_of_item_mission?(item, actor) or
         assignee?(item, actor) do
      :ok
    else
      {:error,
       tool_error(
         "#{item.number} can be marked implemented only by staff, its assignee or a member of one of its missions. You can still claim it."
       )}
    end
  end

  defp member_of_item_mission?(item, %{id: actor_id}) when is_binary(actor_id) do
    # authz: this is the authorization decision, over the actor's own memberships.
    BacklogItem
    |> Ash.Query.filter(id == ^item.id and exists(projects.memberships, user_id == ^actor_id))
    |> Ash.exists?(authorize?: false)
  end

  defp member_of_item_mission?(_item, _actor), do: false

  # B-5422: the assignee is the one asked to do the work.
  defp assignee?(%{assignee_id: assignee_id}, %{id: actor_id}) when is_binary(assignee_id), do: assignee_id == actor_id

  defp assignee?(_item, _actor), do: false

  defp refuse_if_shipped(%{status: :shipped, number: number}, verb),
    do: {:error, tool_error("#{number} is already shipped — nothing to #{verb}.")}

  defp refuse_if_shipped(_item, _verb), do: :ok

  defp fetch_claim(item, agent, host) do
    case existing_claim(item.id, agent, host) do
      nil ->
        {:error,
         tool_error(
           "no claim on #{item.number} for #{claimant_label(agent, host)} — claim it first, or check list_backlog_claims."
         )}

      claim ->
        {:ok, claim}
    end
  end

  # mark_implemented from an unclaimed checkout still has to be attributable, so
  # open the claim implicitly rather than refuse the report.
  defp fetch_or_open_claim(item, args, actor) do
    case existing_claim(item.id, args.agent, args.host) do
      nil ->
        upsert_claim(item, Map.put_new(args, :lease_hours, nil), actor, nil)

      claim ->
        {:ok, claim}
    end
  end

  defp existing_claim(item_id, agent, host) do
    __MODULE__
    |> Ash.Query.filter(backlog_item_id == ^item_id and agent == ^agent and host == ^host)
    |> Ash.Query.limit(1)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [claim | _]} -> claim
      _ -> nil
    end
  end

  # Live claims on the same ticket held by someone else — the fork signal.
  defp other_live_claims(item_id, claimant) do
    now = DateTime.utc_now()

    __MODULE__
    |> Ash.Query.filter(
      backlog_item_id == ^item_id and claimant != ^claimant and state in ^@live_states and
        expires_at > ^now
    )
    |> Ash.Query.sort(renewed_at: :desc)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, claims} -> claims
      _ -> []
    end
  end

  defp describe_claim(claim) do
    %{
      "claimant" => claim.claimant,
      "actor" => claim.actor_label,
      "state" => to_string(claim.state),
      "branch" => claim.branch,
      "note" => claim.note,
      "since" => DateTime.to_iso8601(claim.claimed_at),
      "expires_at" => DateTime.to_iso8601(claim.expires_at)
    }
  end

  defp claimant_label(agent, host), do: "#{agent}@#{host}"

  defp actor_id(%{id: id}) when is_binary(id), do: id
  defp actor_id(_), do: nil

  defp actor_label(%{email: email}) when not is_nil(email), do: to_string(email)
  defp actor_label(%{name: name}) when is_binary(name), do: name
  defp actor_label(_), do: nil

  defp log(item, actor, action, summary, metadata) do
    attrs = %{
      backlog_item_id: item.id,
      actor_id: actor_id(actor),
      action: action,
      summary: summary,
      metadata: metadata
    }

    case BacklogActivity.create(attrs, authorize?: false) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.error("BacklogClaim: #{item.number} #{action} not recorded: #{inspect(reason)}")

        :ok
    end
  end

  # Wrap a message as an InvalidArgument so AshAi renders it for MCP clients
  # (a plain-string error becomes an opaque "unexpected error occurred").
  defp tool_error(message), do: Ash.Error.Action.InvalidArgument.exception(field: :number, message: message)

  defp describe(error) when is_binary(error), do: error

  defp describe(%{__struct__: _} = error) do
    Exception.message(error)
  rescue
    _ -> inspect(error)
  end

  defp describe(error), do: inspect(error)
end
