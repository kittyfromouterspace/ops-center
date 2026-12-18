defmodule OpsCenter.Insight.Queries do
  @moduledoc """
  B-2481: the read side the agent works from — `get_situation` (one
  situation's evidence bundle) and `entity_timeline` (every signal about one
  entity). Read-only.

  Members are returned as SIGNAL rows so the agent cites signal ids
  (B-2482 `record_disposition` checks a citation against `members ∪
  recent_changes`). A member is the `alert_fired` signal of its alert's
  current episode — the correlation job seeds one for any open alert that
  predates the signal store, so every member resolves.
  """

  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Situation

  require Ash.Query

  @timeline_limit 200
  @changes_window_s 24 * 3600

  @row_fields [
    :id,
    :key,
    :rule,
    :rules,
    :status,
    :score,
    :band,
    :scorer_version,
    :title,
    :root_entities,
    :entities,
    :projects,
    :blast_radius,
    :member_count,
    :first_seen_at,
    :last_seen_at,
    :disposition,
    :shadow_disposition,
    :ownership,
    :ownership_evidence
  ]

  @doc "One situation's evidence bundle, or `{:error, :not_found}`."
  @spec get_situation(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_situation(id, opts \\ []) do
    case Ash.get(Situation, id, authorize?: false, error?: false) do
      {:ok, %Situation{} = s} ->
        graph = Keyword.get_lazy(opts, :graph, &EntityGraph.load/0)
        now = Keyword.get(opts, :now, DateTime.utc_now())
        neighbourhood = neighbourhood(s, graph)

        {:ok,
         s
         |> Map.take(@row_fields)
         |> Map.merge(%{
           members: members(s.members),
           evidence_edges: s.evidence,
           factors: s.factors,
           neighbourhood: neighbourhood,
           recent_changes: recent_changes(s.root_entities ++ neighbourhood, now),
           dispositions: dispositions(s.id)
         })}

      {:ok, nil} ->
        {:error, :not_found}

      {:error, _} = err ->
        err
    end
  end

  @doc "Every signal naming `entity`, newest first (at most #{@timeline_limit}). `since` defaults to 7 days ago."
  @spec entity_timeline(String.t(), DateTime.t() | nil) :: {:ok, [map()]}
  def entity_timeline(entity, since \\ nil) do
    since = since || DateTime.shift(DateTime.utc_now(), week: -1)

    {:ok, rows} =
      Signal
      |> Ash.Query.for_read(:for_entity, %{entity: entity, since: since})
      |> Ash.Query.limit(@timeline_limit)
      |> Ash.read(authorize?: false)

    {:ok, Enum.map(rows, &signal_row/1)}
  end

  @doc "The latest `alert_fired` / `log_finding` signal for each member ref."
  @spec members([String.t()]) :: [map()]
  def members([]), do: []

  def members(refs) do
    Signal
    # B-2491: a member is an alert (`alerts:<id>` → its alert_fired signal) or a
    # log finding (`log_findings:<id>` → its log_finding signal).
    |> Ash.Query.filter(kind in [:alert_fired, :log_finding] and source_ref in ^refs)
    |> Ash.Query.sort(observed_at: :desc)
    |> Ash.read!(authorize?: false)
    |> Enum.uniq_by(& &1.source_ref)
    |> Enum.map(&signal_row/1)
  end

  @doc """
  Graph neighbours of a situation's root entities, one typed hop
  (`EntityGraph.neighbours/2`, B-2494): a host's projects, databases and
  services; a project's hosts, database, domains and advised packages; a
  database's projects and primary. For a root the graph has no node for (an
  alert ref, a change), the projects and packages the situation touches.
  """
  @spec neighbourhood(map(), EntityGraph.t()) :: [String.t()]
  def neighbourhood(s, graph) do
    s.root_entities
    |> Enum.flat_map(fn root ->
      case EntityGraph.neighbours(graph, root) do
        [] ->
          Enum.filter(
            s.entities,
            &(String.starts_with?(&1, "project:") or String.starts_with?(&1, "package:"))
          )

        hops ->
          Enum.map(hops, &elem(&1, 1)) ++ services_behind(root, hops, graph)
      end
    end)
    |> Kernel.--(s.root_entities)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A project's managed services are two hops out (project → server → service);
  # they are what a project situation's operator most often needs next.
  defp services_behind("project:" <> _, hops, graph) do
    for {"runs_on", server} <- hops,
        {"runs_service", service} <- EntityGraph.neighbours(graph, server),
        do: service
  end

  defp services_behind(_root, _hops, _graph), do: []

  defp recent_changes([], _now), do: []

  defp recent_changes(refs, now) do
    since = DateTime.shift(now, second: -@changes_window_s)

    Signal
    |> Ash.Query.filter(kind == :change and observed_at >= ^since and fragment("? && ?::text[]", entities, ^refs))
    |> Ash.Query.sort(observed_at: :desc)
    |> Ash.Query.limit(@timeline_limit)
    |> Ash.read!(authorize?: false)
    |> Enum.map(&signal_row/1)
  end

  # B-2482: the verdict history, newest first.
  defp dispositions(situation_id) do
    case OpsCenter.Insight.SituationDisposition.for_situation(situation_id, authorize?: false) do
      {:ok, rows} ->
        rows
        |> Enum.take(20)
        |> Enum.map(
          &Map.take(&1, [
            :id,
            :verdict,
            :mode,
            :root_entity,
            :cited_signal_ids,
            :note,
            :recorded_by,
            :inserted_at
          ])
        )

      _ ->
        []
    end
  end

  defp signal_row(sig), do: Map.take(sig, [:id, :kind, :source_ref, :entities, :facts, :observed_at])
end
