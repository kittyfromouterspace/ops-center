defmodule OpsCenter.Domain.OptimizationMissionFile do
  @moduledoc """
  `propose_optimization_mission` — the advisory, forward-looking sibling of
  `file_agent_finding`.

  Where `file_agent_finding` surfaces a significant issue that is already wrong
  (an unbounded finding a human must remediate), `propose_optimization_mission`
  files an ADVISORY "optimization mission": a suggested platform optimization
  TARGET grounded in measured data — a dimension to move (cost / latency /
  reliability / utilization / waste), the metric that measures it, the current
  baseline, a proposed target, and — crucially — how we would VERIFY the
  improvement (the fitness-function term). It is not a problem report; it is a
  measurable improvement proposal a human can pick up.

  Safety, all deterministic and server-side — identical shape to
  `AgentFindingFile`:

    * FILES A TICKET ONLY — one `BacklogItem` row in family
      "optimization-missions", status `:open`. It touches no infrastructure;
      filing a backlog candidate is an explicitly sanctioned low-risk agent
      action. Its own policy is `actor_present` (so the deliberately non-admin
      ops-agent key can reach it); the inner backlog create runs
      `authorize?: false` — the deterministic filing + attribution are the gate,
      filing a ticket is not an infra mutation.
    * DEDUP — a natural key over {trigger_type, trigger_id}, carried on the
      ticket's `source` as "ops-agent:<type>:<id>", collapses the repeated ops
      cron runs: a repeat resolves to the existing LIVE (not shipped) mission
      ticket and returns it (`deduplicated: true`) rather than piling up
      duplicates. A partial-unique index on `source` (optimization-missions, not
      shipped) makes the collapse race-safe.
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

  # The epic/grouping tag every optimization mission lands under. Also the family
  # half of the dedup index's partial predicate.
  @family "optimization-missions"

  # Bound on the max(number)+1 retry loop when a concurrent write grabs the
  # number we computed (unique_number identity race).
  @max_number_attempts 5

  actions do
    action :file, :map do
      description """
      File an advisory OPTIMIZATION MISSION: a suggested platform optimization
      target grounded in measured data, for a human to pick up. Unlike
      file_agent_finding (which surfaces something already wrong), this proposes
      a measurable improvement — a dimension to move (cost / latency /
      reliability / utilization / waste), the metric, the current baseline, a
      proposed target, and how we would VERIFY the improvement. Files one
      BacklogItem in family "optimization-missions", status open, with the next
      B-NNN number and the author attributed to the MCP identity. Repeated calls
      for the same {trigger_type, trigger_id} resolve to the existing open
      mission (deduplicated=true) instead of spamming the backlog. Returns
      {status, number, deduplicated, backlog_status}, or a legible refusal.
      """

      argument :trigger_type, :string do
        allow_nil? false

        description ~s(Signal class that surfaced the mission: "cost" | "utilization" | "logs" | "reliability" | "config".)
      end

      argument :trigger_id, :string do
        allow_nil? false

        description "The subject — project slug / vm / mission_group / metric name. Together with trigger_type it forms the dedup key on the ticket's source."
      end

      argument :title, :string do
        allow_nil? false
        description "One-line mission title."
      end

      argument :objective, :string do
        allow_nil? false
        description "What to optimize and why it matters. The heart of the mission body."
      end

      argument :dimension, :string do
        allow_nil? false

        description ~s(The axis being optimized: "cost" | "latency" | "reliability" | "utilization" | "waste".)
      end

      argument :metric, :string do
        allow_nil? false

        description "The measurable signal that tracks the dimension (e.g. monthly $ spend, p99 latency ms, CPU utilization %)."
      end

      argument :baseline, :string do
        allow_nil? false
        description "The current measured value of the metric, taken from the data."
      end

      argument :target, :string do
        allow_nil? false
        description "The proposed direction / target value for the metric."
      end

      argument :expected_benefit, :string do
        allow_nil? false
        description "The payoff if the target is reached."
      end

      argument :how_to_measure, :string do
        allow_nil? false

        description "How we verify the improvement — the fitness-function term. What query / signal proves the target was met."
      end

      argument :evidence, :string do
        allow_nil? true
        description "Optional log/metric snippet grounding the mission in the data."
      end

      argument :confidence, :string do
        allow_nil? true

        description ~s(Optional confidence: "high" | "medium" | "low". Derives impact when `impact` is not given: high→4, medium→3, low→2, nil→3.)
      end

      argument :impact, :integer do
        allow_nil? true
        constraints min: 1, max: 5
        description "Optional explicit impact 1-5. Overrides the confidence-derived impact."
      end

      argument :complexity, :integer do
        allow_nil? true
        constraints min: 1, max: 5
        description "Optional explicit complexity 1-5 (default 3)."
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
      # exactly like AgentFindingFile.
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
      {:error, error} -> {:error, tool_error("could not file mission: #{describe(error)}")}
    end
  end

  # Assign the next B-NNN and create. On failure a concurrent write may have
  # taken the same source (dedup collision on the partial-unique index) or the
  # same number (unique_number race): resolve dedup first, else recompute the
  # number and retry — race-safe, mirroring AgentFindingFile.create_with_number/3.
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
      impact: impact_for(args),
      complexity: complexity_for(args)
    }
  end

  # Structured mission body: the optimization contract as clear markdown sections.
  defp build_body(args) do
    sections =
      [
        {"Objective", args.objective},
        {"Dimension", args.dimension},
        {"Metric", args.metric},
        {"Baseline → Target", args.baseline <> " → " <> args.target},
        {"Expected benefit", args.expected_benefit},
        {"How to measure", args.how_to_measure}
      ] ++
        optional_section("Evidence", args[:evidence]) ++
        optional_section("Confidence", args[:confidence])

    body =
      Enum.map_join(sections, "\n\n", fn {heading, value} -> "**#{heading}:** " <> value end)

    body <>
      "\n\n_Proposed by the ops agent from " <>
      args.trigger_type <> " " <> args.trigger_id <> "_"
  end

  defp optional_section(_heading, value) when value in [nil, ""], do: []
  defp optional_section(heading, value), do: [{heading, value}]

  defp source_key(trigger_type, trigger_id), do: "ops-agent:#{trigger_type}:#{trigger_id}"

  # Impact: explicit arg wins, else derive from confidence (high→4, medium→3,
  # low→2, nil→3).
  defp impact_for(%{impact: impact}) when is_integer(impact), do: impact

  defp impact_for(args) do
    case args[:confidence] && String.downcase(to_string(args[:confidence])) do
      "high" -> 4
      "medium" -> 3
      "low" -> 2
      _ -> 3
    end
  end

  # Complexity: explicit arg wins, else default 3.
  defp complexity_for(%{complexity: complexity}) when is_integer(complexity), do: complexity
  defp complexity_for(_args), do: 3

  # Load any existing LIVE (not shipped) mission ticket for this source key.
  # Read privileged, exactly like AgentFindingFile.find_existing/1.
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

  defp describe(error) when is_binary(error), do: error

  defp describe(%{__struct__: _} = error) do
    Exception.message(error)
  rescue
    _ -> inspect(error)
  end

  defp describe(error), do: inspect(error)
end
