defmodule OpsCenter.Domain.AgentFindingFile do
  @moduledoc """
  `file_agent_finding` — the durable counterpart to `create_action_proposal`
  (B-226/B-227 explicitly list "create a backlog candidate / incident draft
  note" as a sanctioned low-risk agent action).

  Where `create_action_proposal` authors a BOUNDED, allow-listed action for a
  human to approve and then `dispatch_approved_action`, `file_agent_finding`
  SURFACES a significant issue that has NO bounded / allow-listed remediation —
  by filing a backlog ticket a human can pick up. It is the create-side of the
  "unbounded finding" path, mirroring the shape of `ActionProposalCreate`.

  Safety, all deterministic and server-side:

    * FILES A TICKET ONLY — one `BacklogItem` row in family
      "ops-agent-findings", status `:open`. It touches no infrastructure;
      filing a backlog candidate is an explicitly sanctioned low-risk agent
      action. Its own policy is `actor_present` (so the deliberately non-admin
      ops-agent key can reach it); the inner backlog create runs
      `authorize?: false` — the deterministic filing + attribution are the gate,
      filing a ticket is not an infra mutation.
    * DEDUP — a natural key over {trigger_type, trigger_id}, carried on the
      ticket's `source` as "ops-agent:<type>:<id>", collapses the 15-minute ops
      cron's repeated runs: a repeat resolves to the existing LIVE (not shipped)
      findings ticket and returns it (`deduplicated: true`) rather than piling up
      duplicates. A partial-unique index on `source` (findings, not shipped)
      makes the collapse race-safe, mirroring `AgentActionProposal`'s dedup_key.
    * ATTRIBUTION — the author (the MCP API-key identity) is stamped on the
      `:filed` `BacklogActivity` row by the existing `LogBacklogActivity` change,
      so no new column is needed on `BacklogItem`.

  No data layer: this resource exists only to host the generic MCP action, which
  delegates to the existing `OpsCenter.Planning.BacklogItem` create action.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.Missions
  alias OpsCenter.Planning.NumberAllocator

  require Ash.Query

  # The epic/grouping tag every ops-agent finding lands under. Also the family
  # half of the dedup index's partial predicate.
  @family "ops-agent-findings"

  # Bound on the max(number)+1 retry loop when a concurrent finding grabs the
  # number we computed (unique_number identity race).
  @max_number_attempts 5

  actions do
    action :file, :map do
      description """
      Surface a significant operational issue that has NO bounded / allow-listed
      remediation by filing a backlog ticket a human can pick up — the durable
      counterpart to create_action_proposal (which is for bounded, approvable
      actions). Files one BacklogItem in family "ops-agent-findings", status
      open, with the next B-NNN number and the author attributed to the MCP
      identity. Repeated calls for the same {trigger_type, trigger_id} resolve to
      the existing open finding (deduplicated=true) instead of spamming the
      backlog. Returns {status, number, deduplicated, backlog_status}, or a
      legible refusal.
      """

      argument :trigger_type, :string do
        allow_nil? false
        description ~s(What surfaced the finding, e.g. "alert" | "log_finding" | "metric".)
      end

      argument :trigger_id, :string do
        allow_nil? false

        description "Stable id of the trigger (e.g. the alert id). Together with trigger_type it forms the dedup key on the ticket's source."
      end

      argument :title, :string do
        allow_nil? false
        description "One-line ticket title."
      end

      argument :summary, :string do
        allow_nil? false
        description "The diagnosis — what is wrong and why it matters. Becomes the ticket body."
      end

      argument :recommended_action, :string do
        allow_nil? false

        description "The human next-step: what a person should do to remediate. Rendered as **Recommended:** in the body."
      end

      argument :severity, :string do
        allow_nil? true

        description ~s(Optional severity, e.g. "critical" | "warning". Derives impact: critical→5, else→3.)
      end

      argument :runbook, :string do
        allow_nil? true
        description "Optional runbook path/link for the remediation."
      end

      argument :project_slugs, {:array, :string} do
        allow_nil? true

        description "Optional: the slug of each mission this is about. Members of those missions can read the ticket. Left out, it is filed under the platform's own mission (ops_center), which only platform admins and staff read."
      end

      run fn input, context ->
        do_file(input.arguments, context.actor)
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      # Any authenticated MCP key may REACH the tool; the deterministic filing +
      # attribution are the gate. The ops-agent key is intentionally non-admin,
      # so the inner backlog create runs privileged inside the run function —
      # exactly like ActionProposalCreate.
      authorize_if actor_present()
    end
  end

  # --- file flow -------------------------------------------------------------

  defp do_file(args, actor) do
    source = source_key(args.trigger_type, args.trigger_id)

    case find_existing(source) do
      {:ok, existing} ->
        {:ok, result(existing, true)}

      :none ->
        create_new(args, actor, source)
    end
  end

  # B-5431: a ticket names a mission; with none named this is the platform's.
  # On an install without that mission the ticket is still filed (see
  # Missions.filing_opts/1): a finding is never lost over this.
  defp create_new(args, actor, source) do
    attrs =
      args
      |> base_attrs(source)
      |> Map.put(:project_slugs, Missions.for_filing(args[:project_slugs]))

    case create_with_number(attrs, actor, @max_number_attempts) do
      {:ok, item} -> {:ok, result(item, false)}
      {:dedup, item} -> {:ok, result(item, true)}
      {:error, error} -> {:error, tool_error("could not file finding: #{describe(error)}")}
    end
  end

  # Assign the next B-NNN and create. On failure a concurrent finding may have
  # taken the same source (dedup collision on the partial-unique index) or the
  # same number (unique_number race): resolve dedup first, else recompute the
  # number and retry — race-safe, mirroring ActionProposalCreate.create_new/5.
  defp create_with_number(attrs, actor, attempts) when attempts > 0 do
    attrs = Map.put(attrs, :number, NumberAllocator.next_number())

    case BacklogItem.create(
           attrs,
           [actor: actor, authorize?: false] ++ Missions.filing_opts(attrs.project_slugs)
         ) do
      {:ok, item} ->
        {:ok, item}

      {:error, error} ->
        case find_existing(attrs.source) do
          {:ok, item} ->
            {:dedup, item}

          :none ->
            if attempts > 1 do
              create_with_number(attrs, actor, attempts - 1)
            else
              {:error, error}
            end
        end
    end
  end

  defp base_attrs(args, source) do
    %{
      title: args.title,
      body: build_body(args),
      family: @family,
      status: :open,
      source: source,
      impact: impact_for(args[:severity]),
      complexity: 3
    }
  end

  # Exact body contract: summary, then the human next-step, an optional runbook,
  # and a provenance footer naming the trigger.
  defp build_body(args) do
    runbook =
      if blank?(args[:runbook]), do: "", else: "\n**Runbook:** " <> args[:runbook]

    args.summary <>
      "\n\n**Recommended:** " <>
      args.recommended_action <>
      runbook <>
      "\n\n_Surfaced by the ops agent from " <>
      args.trigger_type <> " " <> args.trigger_id <> "_"
  end

  defp source_key(trigger_type, trigger_id), do: "ops-agent:#{trigger_type}:#{trigger_id}"

  # Derive impact from severity: critical→5, everything else→3 (a sane default).
  defp impact_for(severity) do
    case severity && String.downcase(to_string(severity)) do
      "critical" -> 5
      _ -> 3
    end
  end

  # Load any existing LIVE (not shipped) findings ticket for this source key.
  # Read privileged, exactly like ActionProposalCreate.find_existing/3.
  defp find_existing(source) do
    BacklogItem
    |> Ash.Query.filter(source == ^source and family == ^@family and status != :shipped)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [item | _]} -> {:ok, item}
      _ -> :none
    end
  rescue
    _ -> :none
  end

  defp result(item, deduplicated?) do
    %{
      "status" => "ok",
      "number" => item.number,
      "deduplicated" => deduplicated?,
      "backlog_status" => to_string(item.status)
    }
  end

  # Wrap a message as an InvalidArgument so AshAi renders it for MCP clients
  # (a plain-string error becomes an opaque "unexpected error occurred").
  defp tool_error(message) do
    Ash.Error.Action.InvalidArgument.exception(field: :title, message: message)
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_), do: false

  defp describe(error) when is_binary(error), do: error

  defp describe(%{__struct__: _} = error) do
    Exception.message(error)
  rescue
    _ -> inspect(error)
  end

  defp describe(error), do: inspect(error)
end
