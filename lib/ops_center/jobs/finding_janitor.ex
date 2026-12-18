defmodule OpsCenter.Jobs.FindingJanitor do
  @moduledoc """
  Closes ops-agent findings whose trigger has cleared (2026-10-01).

  `AgentFindingFile` files a ticket per `{trigger_type, trigger_id}` and dedups
  only against LIVE tickets, but nothing ever closed one. On 2026-10-01 there
  were 76 open findings, 27 of them about alerts resolved weeks earlier
  ("coding_agent all replicas down" from 2026-07-24, "disk at 99%") — the
  queue read as 76 open problems when about a third were history.

  Hourly, for each OPEN ticket in family `ops-agent-findings`:

    * `ops-agent:alert:<alert uuid>` — closed once that alert is `:resolved`
      and has stayed resolved for `@quiet_s` (24 h). An acknowledged alert is
      still true, so it keeps its ticket.
    * `ops-agent:deps:<kind>/<project>[/…]` — closed once the project has had
      NO active `dep_vulnerable` alert for 24 h (the advisories it was about
      are fixed and deployed).

  B-2561 adds two more, because on 2026-11-07 213 findings were open, 161 older
  than 7 days, and this sweep would have closed none of them:

    * `ops-agent:log_finding:<LogFinding uuid>` — closed once that log
      finding has been `:resolved` for `@quiet_s`. Kept while it is open.
    * **age-out** — a finding whose trigger cannot be checked (a slug, an
      alert id that matches no row, metric / provider / vendor / maintenance
      findings) closes after `@age_out_days` with no update and no activity
      (a comment, claim or status flip resets the clock). A live alert, a live
      log finding, a deps finding and `ops-agent:manual` are never aged out.

  Both new closes are SHADOW until `config :ops_center, :finding_janitor_mode,
  :authoritative`: in shadow the verdict is `{:would_close, why}`, logged and
  kept. The alert and deps closes above are unchanged.

  Closing = `BacklogItem.ship/3` with a narrative naming the evidence, so the
  trail says WHY. If the condition recurs, the agent files a fresh ticket —
  the dedup lookup ignores shipped ones.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Repo

  require Ash.Query
  require Logger

  @family "ops-agent-findings"
  @quiet_s 24 * 3600
  @age_out_days 14
  @never_age_out ["ops-agent:manual"]

  @doc "`:shadow` (default) or `:authoritative`: whether the B-2561 closes act."
  def mode, do: Application.get_env(:ops_center, :finding_janitor_mode, :shadow)

  @impl Oban.Worker
  def perform(_job) do
    {closed, kept} = run(DateTime.utc_now())
    Logger.info("FindingJanitor: closed #{closed}, kept #{kept}")
    :ok
  end

  @doc "One sweep. Returns `{closed, kept}`."
  @spec run(DateTime.t()) :: {non_neg_integer(), non_neg_integer()}
  def run(now) do
    Enum.reduce(plan(now), {0, 0}, fn
      {item, {:close, summary}}, {c, k} ->
        case BacklogItem.ship(item, %{summary: summary}, authorize?: false) do
          {:ok, _} ->
            {c + 1, k}

          {:error, e} ->
            Logger.warning("FindingJanitor: #{item.number} not closed: #{inspect(e)}")
            {c, k + 1}
        end

      {item, {:would_close, summary}}, {c, k} ->
        Logger.info("FindingJanitor (shadow): would close #{item.number}: #{summary}")
        {c, k + 1}

      {_item, :keep}, {c, k} ->
        {c, k + 1}
    end)
  end

  @doc """
  The verdict for every open finding, without acting on it — `run/1` ships the
  `{:close, _}` ones. Public so an operator can dry-run the sweep.
  """
  @spec plan(DateTime.t()) :: [
          {struct(), {:close, String.t()} | {:would_close, String.t()} | :keep}
        ]
  def plan(now) do
    items = open_findings()

    facts = %{
      alerts: alerts(alert_ids(items)),
      deps: dep_projects(),
      log_findings: log_findings(log_finding_ids(items)),
      touched: last_touched(items)
    }

    Enum.map(items, &{&1, decide(&1, facts, now)})
  end

  @doc """
  The full verdict for one finding (pure): the source rule first; a finding
  the source cannot decide may age out. The B-2561 closes are gated by
  `mode/0` (`mode` in `facts` overrides it, for tests).
  """
  @spec decide(map(), map(), DateTime.t()) ::
          {:close, String.t()} | {:would_close, String.t()} | :keep
  def decide(item, facts, now) do
    case verdict(item.source, facts, now) do
      {:close, _} = close ->
        close

      :keep ->
        case b2561(item, facts, now) do
          {:close, summary} -> gate(summary, Map.get(facts, :mode, mode()))
          :keep -> :keep
        end
    end
  end

  defp gate(summary, :authoritative), do: {:close, summary}
  defp gate(summary, _shadow), do: {:would_close, summary}

  defp b2561(%{source: "ops-agent:log_finding:" <> raw} = item, facts, now) do
    id = alert_uuid(raw)

    case id && Map.get(Map.get(facts, :log_findings, %{}), id) do
      %{status: :resolved, resolved_at: %DateTime{} = at} = f ->
        if quiet?(at, now),
          do:
            {:close,
             "Auto-closed (FindingJanitor, B-2561): source log finding #{id} (#{f.rule_name} on " <>
               "#{f.scope_key}) resolved at #{DateTime.to_iso8601(at)} and has stayed resolved " <>
               "for 24h+. If it recurs, the ops agent files a fresh finding."},
          else: :keep

      # Live (new / acknowledged / muted) or resolved too recently: still true.
      %{} ->
        :keep

      # No uuid, or no such log finding: nothing can say it is over.
      nil ->
        age_out(item, facts, now)
    end
  end

  defp b2561(item, facts, now) do
    if checkable_live?(item.source, facts), do: :keep, else: age_out(item, facts, now)
  end

  # A trigger that still EXISTS and is not over: an alert id that matches an
  # unresolved alert, or a deps finding (its rule above keeps it only while an
  # advisory is active).
  defp checkable_live?("ops-agent:deps:" <> _, _facts), do: true

  defp checkable_live?("ops-agent:alert:" <> raw, %{alerts: alerts}) do
    case alert_uuid(raw) && Map.get(alerts, alert_uuid(raw)) do
      %{status: status} -> status != :resolved
      nil -> false
    end
  end

  defp checkable_live?(_, _), do: false

  defp age_out(%{source: source} = item, facts, now) do
    touched = Map.get(Map.get(facts, :touched, %{}), item.id) || item.updated_at

    cond do
      is_binary(source) and Enum.any?(@never_age_out, &String.starts_with?(source, &1)) ->
        :keep

      not match?(%DateTime{}, touched) ->
        :keep

      DateTime.diff(now, touched) >= @age_out_days * 86_400 ->
        {:close,
         "Aged out (FindingJanitor, B-2561): no update or activity since " <>
           "#{DateTime.to_iso8601(touched)} (#{@age_out_days}+ days) and the trigger " <>
           "(#{source || "none"}) cannot be checked for whether it is over. If it is still " <>
           "true, the ops agent files a fresh finding: the dedup lookup ignores shipped ones."}

      true ->
        :keep
    end
  end

  @doc """
  Close or keep one finding, by its `source` (pure). `facts.alerts` maps an
  alert id to `%{status, resolved_at, alert_type, service_name}`; `facts.deps`
  maps a project to `%{active?: boolean, last_resolved_at: DateTime | nil}`.
  """
  @spec verdict(String.t() | nil, map(), DateTime.t()) :: {:close, String.t()} | :keep
  def verdict("ops-agent:alert:" <> raw, %{alerts: alerts}, now) do
    id = alert_uuid(raw)

    case id && Map.get(alerts, id) do
      %{status: :resolved, resolved_at: %DateTime{} = at} = a ->
        if quiet?(at, now) do
          {:close,
           "Auto-closed (FindingJanitor): source alert #{id} (#{a.alert_type} on " <>
             "#{a.service_name}) resolved at #{DateTime.to_iso8601(at)} and has stayed " <>
             "resolved for 24h+. If it recurs, the ops agent files a fresh finding."}
        else
          :keep
        end

      _ ->
        :keep
    end
  end

  def verdict("ops-agent:deps:" <> rest, %{deps: deps}, now) do
    with [_kind, project | _] <- String.split(rest, "/"),
         %{active?: false} = d <- Map.get(deps, project, %{active?: false, last_resolved_at: nil}),
         true <- is_nil(d.last_resolved_at) or quiet?(d.last_resolved_at, now) do
      {:close,
       "Auto-closed (FindingJanitor): #{project} has had no active dep_vulnerable alert " <>
         "for 24h+" <>
         if(d.last_resolved_at,
           do: " (last resolved #{DateTime.to_iso8601(d.last_resolved_at)})",
           else: ""
         ) <>
         " — the advisories this finding was about are fixed and deployed."}
    else
      _ -> :keep
    end
  end

  def verdict(_source, _facts, _now), do: :keep

  defp quiet?(at, now), do: DateTime.diff(now, at) >= @quiet_s

  # --- facts ---

  defp open_findings do
    BacklogItem
    |> Ash.Query.filter(family == ^@family and status == :open)
    |> Ash.read!(authorize?: false)
  end

  defp alert_ids(items) do
    for %{source: "ops-agent:alert:" <> raw} <- items, id = alert_uuid(raw), do: id
  end

  # The agent writes the trigger id as `<uuid>`, but also `alert/<uuid>` and
  # `alert-<uuid>` (B-1660, B-1664 — which also defeated the dedup key). Take
  # the first UUID anywhere in it; a non-UUID id (a hand-made slug) is nil.
  @uuid ~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i
  @doc false
  def alert_uuid(raw) do
    case Regex.run(@uuid, raw) do
      [id] -> String.downcase(id)
      _ -> nil
    end
  end

  defp alerts([]), do: %{}

  defp alerts(ids) do
    %{rows: rows} =
      Repo.query!(
        "SELECT id::text, status, resolved_at, alert_type, service_name FROM alerts " <>
          "WHERE id::text = ANY($1)",
        [ids]
      )

    Map.new(rows, fn [id, status, resolved_at, type, service] ->
      {id,
       %{
         status: String.to_existing_atom(status),
         resolved_at: utc(resolved_at),
         alert_type: type,
         service_name: service
       }}
    end)
  end

  defp log_finding_ids(items) do
    for %{source: "ops-agent:log_finding:" <> raw} <- items, id = alert_uuid(raw), do: id
  end

  defp log_findings([]), do: %{}

  defp log_findings(ids) do
    %{rows: rows} =
      Repo.query!(
        "SELECT id::text, status, resolved_at, rule_name, scope_key FROM log_findings " <>
          "WHERE id::text = ANY($1)",
        [ids]
      )

    Map.new(rows, fn [id, status, resolved_at, rule, scope] ->
      {id,
       %{
         status: String.to_existing_atom(status),
         resolved_at: utc(resolved_at),
         rule_name: rule,
         scope_key: scope
       }}
    end)
  end

  # The newest activity (comment, claim, status flip…) per finding; the item's
  # own updated_at counts too.
  defp last_touched([]), do: %{}

  defp last_touched(items) do
    ids = Enum.map(items, &Ecto.UUID.dump!(&1.id))

    %{rows: rows} =
      Repo.query!(
        "SELECT backlog_item_id, max(inserted_at) FROM backlog_activities " <>
          "WHERE backlog_item_id = ANY($1) GROUP BY 1",
        [ids]
      )

    activity = Map.new(rows, fn [id, at] -> {Ecto.UUID.cast!(id), utc(at)} end)

    Map.new(items, fn item ->
      {item.id,
       [item.updated_at, activity[item.id]]
       |> Enum.filter(&match?(%DateTime{}, &1))
       |> Enum.max(DateTime, fn -> nil end)}
    end)
  end

  defp dep_projects do
    %{rows: rows} =
      Repo.query!("""
      SELECT split_part(service_name, '/', 1),
             bool_or(status <> 'resolved'),
             max(resolved_at)
      FROM alerts WHERE alert_type = 'dep_vulnerable'
      GROUP BY 1
      """)

    Map.new(rows, fn [project, active?, last] ->
      {project, %{active?: active?, last_resolved_at: utc(last)}}
    end)
  end

  defp utc(nil), do: nil
  defp utc(%DateTime{} = dt), do: dt
  defp utc(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")
end
