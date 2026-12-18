defmodule OpsCenter.Domain.AgentActionProposal do
  @moduledoc """
  Durable proposal and approval record for agent-suggested operations.

  B-226 deliberately stops at proposal review. Execution is reserved for B-227
  and must re-check policy before dispatching any primitive.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Policy
  alias OpsCenter.Notifications.Audience

  # The proposal lifecycle. Declared once so the `:visible` read facet (B-805)
  # and the `status` attribute cannot drift apart — a facet that accepts a
  # status the attribute rejects would be a filter nobody could ever match.
  #
  # `:executing` (B-1583) is the in-flight claim: an atomic
  # UPDATE ... WHERE status = 'approved' moves the proposal here BEFORE the
  # action runs, so two concurrent dispatches of one approval cannot both
  # execute. A crash mid-dispatch leaves the proposal here — visible, and
  # refused by the claim until a human looks.
  @statuses [
    :draft,
    :awaiting_approval,
    :approved,
    :executing,
    :rejected,
    :executed,
    :failed,
    :superseded
  ]

  @doc "The proposal lifecycle statuses."
  def statuses, do: @statuses

  postgres do
    table "agent_action_proposals"
    repo OpsCenter.Repo

    references do
      reference :approved_by_user, on_delete: :nilify
    end

    custom_indexes do
      index [:status, :inserted_at]
      index [:scope_key]
      index [:tool_name]
      index [:idempotency_key], unique: true, where: "idempotency_key IS NOT NULL"

      # B-545 / create-side: natural dedup key over {trigger_type, trigger_id,
      # tool_name} so repeated agent shadow runs collapse onto one proposal
      # instead of piling up duplicates. Partial + unique, like idempotency_key.
      index [:dedup_key], unique: true, where: "dedup_key IS NOT NULL"
    end
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :visible
    define :recent, action: :recent
    define :dispatches, action: :dispatches
    define :create_proposal, action: :create
    define :approve, args: [:approval_reason]
    define :graduate, args: [:approve?, :annotation]
    define :reject, args: [:approval_reason]
    define :mark_executed, args: [:idempotency_key, :outcome]
    define :mark_failed, args: [:idempotency_key, :outcome]
    define :mark_outcome_feedback, args: [:outcome_feedback]
  end

  actions do
    defaults [:read, :destroy]

    read :recent do
      prepare build(sort: [inserted_at: :desc], limit: 50)
    end

    # Dispatch-audit surface (B-544 / OC-C): every proposal that has been
    # dispatched (executed or failed), newest first. Feeds the /dispatch-audit
    # LiveView and answers "what was dispatched, by which approval, by whom, with
    # what outcome" from the reused approval/idempotency/executed_by fields.
    read :dispatches do
      filter expr(not is_nil(executed_at))
      prepare build(sort: [executed_at: :desc], limit: 100)
    end

    # B-805: the read side of `create_action_proposal`. Without it the propose →
    # approve → dispatch loop had no way to observe step 2: an agent authored a
    # proposal, got `awaiting_approval`, and could only discover the human's
    # decision by re-calling the WRITE tool and reading `proposal_status` off
    # its dedup response. That works, is undocumented, and is indistinguishable
    # from a retry.
    #
    # Scoping is done by AUTHORIZATION, not by an argument: the read policy lets
    # an admin see everything and any other authenticated caller see only rows
    # it authored (a filter check, so a non-admin gets its own rows rather than
    # a refusal). One action therefore answers "my proposals" for the ops agent
    # and "all proposals" for an operator, with no bypassable `all: true` flag.
    read :visible do
      argument :status, :atom do
        allow_nil? true
        constraints one_of: @statuses
      end

      filter expr(is_nil(^arg(:status)) or status == ^arg(:status))
      prepare build(sort: [inserted_at: :desc], limit: 50)
    end

    create :create do
      primary? true

      accept [
        :trigger_type,
        :trigger_id,
        :scope_key,
        :diagnosis,
        :proposed_action,
        :tool_name,
        :tool_args,
        :memory_refs
      ]

      change fn changeset, context ->
        tool_name = Ash.Changeset.get_attribute(changeset, :tool_name)
        decision = Policy.classify_proposal(tool_name)
        actor = context && Map.get(context, :actor)

        changeset
        |> Ash.Changeset.force_change_attribute(:risk_level, decision.risk_level)
        |> Ash.Changeset.force_change_attribute(:status, decision.status)
        |> Ash.Changeset.force_change_attribute(:policy_result, stringify_policy_result(decision))
        |> stamp_author(actor)
        |> stamp_dedup_key()
      end

      # B-2291: the phone pings when a proposal starts waiting on a human.
      # Admin devices only (approvals are an admin surface); best-effort and
      # rescue-all inside the dispatcher — a push failure never blocks the
      # authoring path. No-op silently when nobody has registered a phone.
      change after_action(fn _changeset, proposal, _context ->
               if proposal.status == :awaiting_approval do
                 OpsCenter.Agent.MobilePush.notify_approval(
                   "proposal: #{proposal.tool_name}",
                   "#{proposal.created_by_email} — #{String.slice(proposal.proposed_action || "", 0, 140)}",
                   %{"proposal_id" => proposal.id}
                 )

                 # B-3024: a new card is an approvals invalidation, scoped to
                 # admins + the proposal's project members.
                 Audience.broadcast_approval(Audience.project_id_for_proposal(proposal),
                   proposal_id: proposal.id,
                   reason: :created
                 )
               end

               {:ok, proposal}
             end)
    end

    # B-1611: policy graduation, run privileged by OpsCenter.Agent.AutoApprove
    # right after authoring. `approve?: false` (shadow) only records the
    # annotation on policy_result; `approve?: true` also approves — stamped
    # with a policy approver + reason prefix that ActionDispatch re-checks
    # against the CURRENT config at dispatch. Only an :awaiting_approval,
    # approvable, executable proposal can be graduated.
    update :graduate do
      accept []
      require_atomic? false

      argument :approve?, :boolean, allow_nil?: false
      argument :annotation, :map, allow_nil?: false

      change fn changeset, _context ->
        approve? = Ash.Changeset.get_argument(changeset, :approve?)
        annotation = Ash.Changeset.get_argument(changeset, :annotation)
        data = changeset.data

        cond do
          not Policy.approvable_proposal?(data) ->
            Ash.Changeset.add_error(changeset, "proposal is not approvable under policy")

          not Policy.executable_proposal?(%{tool_name: data.tool_name, status: :approved}) ->
            Ash.Changeset.add_error(changeset, "tool is not executable")

          true ->
            changeset =
              Ash.Changeset.force_change_attribute(
                changeset,
                :policy_result,
                Map.put(data.policy_result || %{}, "auto_approve", annotation)
              )

            if approve? do
              changeset
              |> Ash.Changeset.force_change_attribute(:status, :approved)
              |> Ash.Changeset.force_change_attribute(
                :approval_reason,
                "#{AutoApprove.reason_prefix()}: #{data.tool_name} is graduated"
              )
              |> Ash.Changeset.force_change_attribute(
                :approved_by_email,
                AutoApprove.approver()
              )
              |> Ash.Changeset.force_change_attribute(:approved_at, DateTime.utc_now())
            else
              changeset
            end
        end
      end
    end

    update :approve do
      accept []
      require_atomic? false

      argument :approval_reason, :string do
        allow_nil? false
      end

      change fn changeset, %{actor: actor} ->
        reason = Ash.Changeset.get_argument(changeset, :approval_reason)

        cond do
          not Policy.approvable_proposal?(changeset.data) ->
            Ash.Changeset.add_error(changeset, "proposal is not approvable under policy")

          # B-4845: a human approval is a second pair of eyes; the author
          # (person or agent key) cannot be it.
          self_approval?(changeset.data, actor) ->
            Ash.Changeset.add_error(changeset, "the author of a proposal cannot approve it")

          String.trim(reason || "") == "" ->
            Ash.Changeset.add_error(changeset, "approval reason is required")

          true ->
            changeset
            |> Ash.Changeset.force_change_attribute(:status, :approved)
            |> Ash.Changeset.force_change_attribute(:approval_reason, reason)
            |> Ash.Changeset.force_change_attribute(:approved_by_user_id, actor && actor.id)
            |> Ash.Changeset.force_change_attribute(:approved_by_email, actor_email(actor))
            |> Ash.Changeset.force_change_attribute(:approved_at, DateTime.utc_now())
        end
      end

      # B-3024: approving removes a card — emit the invalidation from the
      # resource action so every decision path (REST, MCP) is covered.
      change after_action(fn _changeset, proposal, _context ->
               broadcast_decision(proposal)
               {:ok, proposal}
             end)
    end

    update :reject do
      accept []
      require_atomic? false

      argument :approval_reason, :string do
        allow_nil? false
      end

      change fn changeset, %{actor: actor} ->
        reason = Ash.Changeset.get_argument(changeset, :approval_reason)

        cond do
          changeset.data.status in [:executed, :failed] ->
            Ash.Changeset.add_error(changeset, "executed proposals cannot be rejected")

          String.trim(reason || "") == "" ->
            Ash.Changeset.add_error(changeset, "rejection reason is required")

          true ->
            changeset
            |> Ash.Changeset.force_change_attribute(:status, :rejected)
            |> Ash.Changeset.force_change_attribute(:approval_reason, reason)
            |> Ash.Changeset.force_change_attribute(:approved_by_user_id, actor && actor.id)
            |> Ash.Changeset.force_change_attribute(:approved_by_email, actor_email(actor))
            |> Ash.Changeset.force_change_attribute(:approved_at, DateTime.utc_now())
        end
      end

      # B-3024: rejecting removes a card too.
      change after_action(fn _changeset, proposal, _context ->
               broadcast_decision(proposal)
               {:ok, proposal}
             end)
    end

    update :mark_executed do
      accept []
      require_atomic? false

      argument :idempotency_key, :string do
        allow_nil? false
      end

      argument :outcome, :string do
        allow_nil? false
      end

      change fn changeset, %{actor: actor} ->
        changeset
        |> Ash.Changeset.force_change_attribute(:status, :executed)
        |> Ash.Changeset.force_change_attribute(
          :idempotency_key,
          Ash.Changeset.get_argument(changeset, :idempotency_key)
        )
        |> Ash.Changeset.force_change_attribute(
          :outcome,
          Ash.Changeset.get_argument(changeset, :outcome)
        )
        |> Ash.Changeset.force_change_attribute(:executed_at, DateTime.utc_now())
        |> Ash.Changeset.force_change_attribute(:executed_by_user_id, actor && actor.id)
        |> Ash.Changeset.force_change_attribute(:executed_by_email, actor_email(actor))
      end
    end

    update :mark_failed do
      accept []
      require_atomic? false

      argument :idempotency_key, :string do
        allow_nil? false
      end

      argument :outcome, :string do
        allow_nil? false
      end

      change fn changeset, %{actor: actor} ->
        changeset
        |> Ash.Changeset.force_change_attribute(:status, :failed)
        |> Ash.Changeset.force_change_attribute(
          :idempotency_key,
          Ash.Changeset.get_argument(changeset, :idempotency_key)
        )
        |> Ash.Changeset.force_change_attribute(
          :outcome,
          Ash.Changeset.get_argument(changeset, :outcome)
        )
        |> Ash.Changeset.force_change_attribute(:executed_at, DateTime.utc_now())
        |> Ash.Changeset.force_change_attribute(:executed_by_user_id, actor && actor.id)
        |> Ash.Changeset.force_change_attribute(:executed_by_email, actor_email(actor))
      end
    end

    # B-1583: the atomic claim that closes the executor's check-then-act race.
    # `require_atomic?` keeps this a single UPDATE, so run over a query
    # filtered on `status == :approved` it is a real claim: two concurrent
    # dispatches of the same approval cannot both flip it — the loser matches
    # zero rows and is told the dispatch is already in flight.
    update :claim_dispatch do
      accept []
      require_atomic? true
      change set_attribute(:status, :executing)
    end

    update :mark_outcome_feedback do
      accept []
      require_atomic? false

      argument :outcome_feedback, :atom do
        allow_nil? false
        constraints one_of: [:good, :bad]
      end

      change fn changeset, _context ->
        changeset
        |> Ash.Changeset.force_change_attribute(
          :outcome_feedback,
          Ash.Changeset.get_argument(changeset, :outcome_feedback)
        )
        |> Ash.Changeset.force_change_attribute(:outcome_feedback_at, DateTime.utc_now())
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)

      # B-805: a caller may always read the proposals it AUTHORED, whatever its
      # role. Without this the loop was unobservable from the one side that
      # needs it: the ops-agent key is deliberately non-admin (propose/dispatch
      # reach the resource through privileged generic actions), so an
      # admin-only read meant the agent could never see whether a human had
      # approved its own proposal.
      #
      # This is a filter check, so a non-admin caller gets its own rows rather
      # than a refusal — and cannot enumerate anyone else's.
      authorize_if expr(created_by_user_id == ^actor(:id))
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :trigger_type, :string do
      public? true
    end

    attribute :trigger_id, :string do
      public? true
    end

    attribute :scope_key, :string do
      public? true
    end

    attribute :status, :atom do
      constraints one_of: @statuses
      default :draft
      allow_nil? false
      public? true
    end

    attribute :risk_level, :atom do
      constraints one_of: [:observe, :recommend, :guarded, :destructive]
      default :recommend
      allow_nil? false
      public? true
    end

    attribute :policy_result, :map do
      default %{}
      allow_nil? false
      public? true
    end

    attribute :diagnosis, :string do
      public? true
    end

    attribute :proposed_action, :string do
      allow_nil? false
      public? true
    end

    attribute :tool_name, :string do
      allow_nil? false
      public? true
    end

    attribute :tool_args, :map do
      default %{}
      allow_nil? false
      public? true
    end

    attribute :memory_refs, {:array, :map} do
      default []
      allow_nil? false
      public? true
    end

    # Author attribution (B-545 / create-side). Who AUTHORED the proposal — for an
    # agent-authored proposal this is the ops-agent MCP-key identity. Mirrors the
    # plain executed_by_* attribution pair (no FK relationship); the author and
    # the human approver can differ, so authoring is recorded on its own side.
    attribute :created_by_user_id, :uuid do
      public? true
    end

    attribute :created_by_email, :string do
      public? true
    end

    # Natural dedup key over {trigger_type, trigger_id, tool_name} (partial-unique
    # index). Present only when trigger_type + trigger_id are both given; a repeat
    # create resolves to the existing proposal instead of a duplicate.
    attribute :dedup_key, :string do
      public? true
    end

    attribute :approved_by_user_id, :uuid do
      public? true
    end

    attribute :approved_by_email, :string do
      public? true
    end

    attribute :approval_reason, :string do
      public? true
    end

    attribute :approved_at, :utc_datetime_usec do
      public? true
    end

    attribute :executed_at, :utc_datetime_usec do
      public? true
    end

    # Audit: who dispatched the execution (manifest §4 invariant 6, R15). The
    # approval and the execution can be different operators, so attribution is
    # recorded on both sides — approved_by_* above, executed_by_* here.
    attribute :executed_by_user_id, :uuid do
      public? true
    end

    attribute :executed_by_email, :string do
      public? true
    end

    attribute :outcome, :string do
      public? true
    end

    attribute :idempotency_key, :string do
      public? true
    end

    attribute :outcome_feedback, :atom do
      constraints one_of: [:good, :bad]
      public? true
    end

    attribute :outcome_feedback_at, :utc_datetime_usec do
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :approved_by_user, OpsCenter.Accounts.User do
      source_attribute :approved_by_user_id
      allow_nil? true
      public? true
    end
  end

  # B-3024: a decision removes an approval card. Scoped to the proposal's
  # project so a non-member never learns that someone else's card vanished.
  defp broadcast_decision(proposal) do
    Audience.broadcast_approval(Audience.project_id_for_proposal(proposal),
      proposal_id: proposal.id,
      reason: :decided
    )
  end

  defp stringify_policy_result(decision) do
    %{
      "risk_level" => to_string(decision.risk_level),
      "status" => to_string(decision.status),
      "approval_required" => decision.approval_required?,
      "reason" => decision.reason
    }
  end

  defp actor_email(%{email: email}), do: to_string(email)
  defp actor_email(_actor), do: nil

  # Stamp the author from the acting identity, but never clobber an author already
  # provided (e.g. a caller that sets it explicitly). Idempotent for re-runs.
  defp stamp_author(changeset, nil), do: changeset

  defp stamp_author(changeset, actor) do
    changeset
    |> Ash.Changeset.force_change_attribute(:created_by_user_id, Map.get(actor, :id))
    |> Ash.Changeset.force_change_attribute(:created_by_email, actor_email(actor))
  end

  # Compute the natural dedup key only when the trigger fully identifies the work.
  # A "manual" proposal without a trigger_id has no stable key, so it never dedups.
  defp stamp_dedup_key(changeset) do
    trigger_type = changeset |> Ash.Changeset.get_attribute(:trigger_type) |> blank_to_nil()
    trigger_id = changeset |> Ash.Changeset.get_attribute(:trigger_id) |> blank_to_nil()
    tool_name = changeset |> Ash.Changeset.get_attribute(:tool_name) |> blank_to_nil()

    case {trigger_type, trigger_id, tool_name} do
      {t, i, n} when is_binary(t) and is_binary(i) and is_binary(n) ->
        Ash.Changeset.force_change_attribute(changeset, :dedup_key, "propose:#{t}:#{i}:#{n}")

      _ ->
        changeset
    end
  end

  @doc "Natural dedup key over {trigger_type, trigger_id, tool_name}, or nil when the trigger is incomplete."
  def dedup_key(trigger_type, trigger_id, tool_name) do
    case {blank_to_nil(trigger_type), blank_to_nil(trigger_id), blank_to_nil(to_string_or_nil(tool_name))} do
      {t, i, n} when is_binary(t) and is_binary(i) and is_binary(n) -> "propose:#{t}:#{i}:#{n}"
      _ -> nil
    end
  end

  defp to_string_or_nil(nil), do: nil
  defp to_string_or_nil(value), do: to_string(value)

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: value)

  defp blank_to_nil(value), do: value

  defp self_approval?(%{created_by_user_id: author_id}, %{id: actor_id})
       when is_binary(author_id) and author_id == actor_id, do: true

  defp self_approval?(_proposal, _actor), do: false
end
