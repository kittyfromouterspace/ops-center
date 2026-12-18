defmodule OpsCenter.MissionProgress do
  @moduledoc """
  B-3140: the read-only data behind the per-mission situational-awareness panel.

  The mission workspace used to answer only "is this thing up?". This module
  assembles the four questions an operator actually asks when they open a
  project:

    * where are we going — the backlog families with work in flight;
    * what is planned — the open tickets, ranked by impact then by age;
    * where did we come from — the recently shipped tickets, newest first;
    * what is not trusted yet — soaks (deployed, observing) and tickets whose
      code is merely on a checkout, still owed a deploy.

  It also pulls the correlated `OpsCenter.Insight.Situation` rows naming this
  project, so the SOC view is the same shadow situation board Mission Control
  shows, scoped to one project. Nothing here writes: every read is wrapped in
  `OpsCenter.Ash.SafeRead` so a transient DB failure degrades to an empty
  section instead of crashing the LiveView (manifest §1.5).

  The placement of the data assembly here (rather than in the LiveView) keeps
  the ordering rules testable without a browser and lets the panel refresh on
  demand.
  """

  import Ash.Query

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Project
  alias OpsCenter.Insight.Situation
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem

  require Ash.Query
  require Logger

  # A family is "under way" when it holds a ticket that has moved past plain
  # `open`, or when somebody holds a live claim on one of its tickets. A family
  # with nothing but untouched open tickets is a plan, not work in flight.
  @under_way_statuses [:design, :partial, :implemented_local, :soak]
  @open_statuses [:open, :design, :partial, :implemented_local]

  # The panels list tickets from these statuses only; everything else
  # (shipped, superseded, deferred, …) is represented by a count and the
  # bounded "recently closed" list. Loading the whole history dominated the
  # dashboard's load time — ops_center itself has thousands of shipped
  # tickets (B-3314).
  @panel_statuses [:open, :design, :partial, :implemented_local, :soak]

  # How many recent ship events (fleet-wide) to scan for the closed list, and
  # the bounded fallback read when a project's shipments are older than that
  # window or predate the activity trail.
  @closed_activity_window 200
  @closed_fallback_limit 24

  @max_open 25
  @max_closed 12
  @max_families 6
  @max_family_items 4
  @max_situations 8
  @max_campaigns 6

  @type dashboard :: %{
          campaigns: [map()],
          families: [map()],
          open: [map()],
          closed: [map()],
          soaking: [map()],
          awaiting_deploy: [map()],
          situations: [map()],
          counts: map(),
          fetched_at: DateTime.t()
        }

  @spec empty_dashboard() :: dashboard()
  def empty_dashboard do
    %{
      campaigns: [],
      families: [],
      open: [],
      closed: [],
      soaking: [],
      awaiting_deploy: [],
      situations: [],
      counts: %{
        campaigns: 0,
        families: 0,
        open: 0,
        closed: 0,
        soaking: 0,
        awaiting_deploy: 0,
        situations: 0
      },
      fetched_at: DateTime.utc_now()
    }
  end

  @spec dashboard(Project.t()) :: dashboard()
  def dashboard(%Project{} = project) do
    items = read_items(project.slug)

    open_items =
      items
      |> Enum.filter(&(&1.status in @open_statuses))
      |> Enum.sort_by(fn item ->
        {-(item.impact || 0), unix(item.inserted_at), item.number || ""}
      end)

    soaking =
      items
      |> Enum.filter(&(&1.status == :soak))
      |> Enum.sort_by(fn item ->
        {soak_deadline(item), -(item.impact || 0), item.number || ""}
      end)

    awaiting_deploy =
      items
      |> Enum.filter(&(&1.status == :implemented_local))
      |> Enum.sort_by(fn item ->
        {-(item.impact || 0), unix(item.updated_at), item.number || ""}
      end)

    families = build_families(items)
    campaigns = build_campaigns(project.slug)

    situations = read_situations(project.slug)
    closed = build_closed(project.slug)
    closed_count = closed_count(project.slug)

    %{
      campaigns: campaigns,
      families: families,
      open: Enum.map(Enum.take(open_items, @max_open), &ticket/1),
      closed: closed,
      soaking: Enum.map(soaking, &soak/1),
      awaiting_deploy: Enum.map(awaiting_deploy, &ticket/1),
      situations: situations,
      counts: %{
        campaigns: length(campaigns),
        families: length(families),
        open: length(open_items),
        closed: closed_count,
        soaking: length(soaking),
        awaiting_deploy: length(awaiting_deploy),
        situations: length(situations)
      },
      fetched_at: DateTime.utc_now()
    }
  end

  # `by_project` is the B-298 read that joins through BacklogItemProject, i.e.
  # the product membership facet every other per-project view uses. Authorize
  # false is deliberate: MissionLive already ran `require_project_access/2`,
  # and a policy-filtered read would hide tickets from mission users.
  #
  # B-3314: the read is bounded to @panel_statuses — the shipped history (the
  # bulk of any long-lived project) is covered by closed_count/1 and
  # build_closed/1 instead.
  defp read_items(slug) do
    BacklogItem
    |> Ash.Query.for_read(:by_project, %{project: slug})
    |> filter(status in ^@panel_statuses)
    |> SafeRead.read(authorize?: false)
    |> case do
      {:ok, items} -> items
      {:error, _} -> []
    end
  end

  # Only the shipped total needs the full history — and a count is all it
  # takes. `Ash.count` runs the aggregate through the same B-298 join.
  defp closed_count(slug) do
    BacklogItem
    |> Ash.Query.for_read(:by_project, %{project: slug})
    |> filter(status == :shipped)
    |> Ash.count(authorize?: false)
    |> case do
      {:ok, count} -> count
      {:error, _} -> 0
    end
  end

  # The "recently closed" list is the newest ship EVENTS, not a scan of every
  # shipped ticket: take the newest ship activities, keep this project's
  # tickets among them in ship-date order. When fewer than @max_closed come
  # out of that window — the project ships rarely, or tickets predate the
  # activity trail — fall back to a bounded updated_at-ordered read marked
  # `approximate?:`, the same disclosure the legacy path made.
  defp build_closed(slug) do
    ship_dates = recent_ship_dates()
    closed = closed_from_ship_dates(slug, ship_dates)

    if length(closed) >= @max_closed do
      closed
    else
      closed
      |> Kernel.++(approximate_closed(slug, MapSet.new(Enum.map(closed, & &1.id))))
      |> Enum.sort_by(& &1.closed_at, {:desc, DateTime})
      |> Enum.take(@max_closed)
    end
  end

  defp recent_ship_dates do
    BacklogActivity
    |> filter(action == :shipped)
    |> sort(inserted_at: :desc)
    |> limit(@closed_activity_window)
    |> SafeRead.read(authorize?: false)
    |> case do
      {:ok, rows} ->
        # Newest first; keep each ticket's newest ship event (a ticket can be
        # shipped, reopened and shipped again).
        Enum.reduce(rows, %{}, fn row, acc ->
          Map.put_new(acc, row.backlog_item_id, row.inserted_at)
        end)

      {:error, _} ->
        %{}
    end
  end

  defp closed_from_ship_dates(_slug, ship_dates) when map_size(ship_dates) == 0, do: []

  defp closed_from_ship_dates(slug, ship_dates) do
    BacklogItem
    |> Ash.Query.for_read(:by_project, %{project: slug})
    |> filter(id in ^Map.keys(ship_dates))
    |> SafeRead.read(authorize?: false)
    |> case do
      {:ok, items} ->
        items
        |> Enum.map(fn item -> {item, Map.fetch!(ship_dates, item.id)} end)
        |> Enum.sort_by(fn {_item, at} -> at end, {:desc, DateTime})
        |> Enum.take(@max_closed)
        |> Enum.map(fn {item, at} -> closed_entry(item, at, false) end)

      {:error, _} ->
        []
    end
  end

  defp approximate_closed(slug, already) do
    BacklogItem
    |> Ash.Query.for_read(:by_project, %{project: slug})
    |> filter(status == :shipped)
    |> sort(updated_at: :desc)
    |> limit(@closed_fallback_limit)
    |> SafeRead.read(authorize?: false)
    |> case do
      {:ok, items} ->
        items
        |> Enum.reject(&MapSet.member?(already, &1.id))
        |> Enum.map(fn item -> closed_entry(item, item.updated_at, true) end)

      {:error, _} ->
        []
    end
  end

  defp closed_entry(item, at, approximate?) do
    %{
      id: item.id,
      number: item.number,
      title: item.title,
      family: item.family,
      impact: item.impact,
      closed_at: at,
      # A legacy shipped item can predate the activity trail; `updated_at`
      # is an approximation, marked as such rather than silently passed off
      # as the ship event.
      approximate?: approximate?,
      days_ago: days_ago(at)
    }
  end

  defp read_situations(slug) do
    case SafeRead.read(Situation, action: :open, authorize?: false) do
      {:ok, all} ->
        all
        |> Enum.filter(&(slug in (&1.projects || [])))
        |> Enum.take(@max_situations)
        |> Enum.map(fn s ->
          %{
            id: s.id,
            title: s.title,
            band: s.band || "P4",
            score: s.score,
            status: s.status,
            rule: s.rule,
            ownership: s.ownership,
            projects: s.projects || [],
            member_count: s.member_count,
            disposition: s.disposition,
            shadow_disposition: s.shadow_disposition,
            first_seen_at: s.first_seen_at
          }
        end)

      {:error, _} ->
        []
    end
  end

  defp build_families(items) do
    items
    |> Enum.filter(fn item -> not blank?(item.family) end)
    |> Enum.filter(&under_way?/1)
    |> Enum.group_by(& &1.family)
    |> Enum.map(fn {name, group} ->
      ranked = Enum.sort_by(group, &{-(&1.impact || 0), &1.number || ""})

      %{
        name: name,
        count: length(group),
        max_impact: group |> Enum.map(&(&1.impact || 0)) |> Enum.max(&>=/2, fn -> 0 end),
        # `claimants` is loaded by the :by_project read; an empty list means the
        # work is in a non-open status but nobody currently holds the lease.
        claimants:
          group
          |> Enum.flat_map(&(&1.claimants || []))
          |> Enum.uniq(),
        statuses:
          group
          |> Enum.map(& &1.status)
          |> Enum.uniq()
          |> Enum.sort_by(&status_rank/1),
        items: ranked |> Enum.take(@max_family_items) |> Enum.map(&ticket/1)
      }
    end)
    |> Enum.sort_by(&{-&1.max_impact, -&1.count, &1.name})
    |> Enum.take(@max_families)
  end

  # B-3262: campaigns mirror the family band but carry a stage instead of a
  # backlog status. Until B-3244 ships there is no KPI value, so the display is
  # explicitly "not reporting" rather than a zero (the KPI contract's rule).
  defp build_campaigns(project_slug) do
    [project_slug: project_slug]
    |> OpsCenter.Campaigns.list_campaigns()
    |> Enum.sort_by(fn campaign -> {-(campaign.impact || 0), campaign.slug} end)
    |> Enum.take(@max_campaigns)
    |> Enum.map(fn campaign ->
      %{
        name: campaign.name,
        slug: campaign.slug,
        stage: campaign.stage,
        stage_label: campaign.stage |> Atom.to_string() |> String.upcase(),
        mode: campaign.mode,
        impact: campaign.impact,
        primary_metric_key: campaign.primary_metric_key || "—",
        metric_display: "not reporting",
        claimant_badges:
          [campaign.owner_email, campaign.actor_email]
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq(),
        paused: campaign.paused,
        blocked: campaign.blocked,
        trust: nil,
        family: campaign.family
      }
    end)
  rescue
    e ->
      # Same contract as the other sections: a transient campaign read degrades
      # to empty instead of crashing the progress panel it feeds.
      Logger.warning("MissionProgress.build_campaigns failed for #{project_slug}: #{Exception.message(e)}")

      []
  end

  defp under_way?(item) do
    item.status in @under_way_statuses or (item.live_claim_count || 0) > 0
  end

  defp status_rank(:soak), do: 0
  defp status_rank(:implemented_local), do: 1
  defp status_rank(:partial), do: 2
  defp status_rank(:design), do: 3
  defp status_rank(_), do: 4

  defp ticket(item) do
    %{
      id: item.id,
      number: item.number,
      title: item.title,
      family: item.family,
      impact: item.impact,
      complexity: item.complexity,
      status: item.status,
      age_days: days_ago(item.inserted_at),
      claimants: item.claimants || [],
      implemented_local_claimants: item.implemented_local_claimants || [],
      comment_count: item.comment_count || 0
    }
  end

  defp soak(item) do
    item
    |> ticket()
    |> Map.merge(%{
      soak_until: item.soak_until,
      soak_rule: item.soak_rule,
      graduation_ready?: graduation_ready?(item.soak_until)
    })
  end

  defp soak_deadline(item) do
    case item.soak_until do
      %DateTime{} = at -> unix(at)
      _ -> 9_999_999_999_999
    end
  end

  defp graduation_ready?(%DateTime{} = at), do: DateTime.compare(at, DateTime.utc_now()) != :gt
  defp graduation_ready?(_), do: false

  defp days_ago(nil), do: nil

  defp days_ago(%DateTime{} = at), do: max(0, div(DateTime.diff(DateTime.utc_now(), at, :second), 86_400))

  defp days_ago(_), do: nil

  defp unix(nil), do: 0
  defp unix(%DateTime{} = at), do: DateTime.to_unix(at)

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_), do: false
end
