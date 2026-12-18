defmodule OpsCenter.Jobs.WeeklyNoiseReport do
  @moduledoc """
  Weekly cron job that emits a ReconcilerNoiseReport to the admin
  Discord #monitoring channel (proposal §5.5).

  Reports:
  - Top 5 firing rules by count
  - Top 5 fastest auto-resolves
  - Current 30-day attainment for every SLI (per-scope where applicable)
  - Unreviewed incidents count (§9.4)
  - Scopes that sat in maintenance > 10% of window (§8.2)
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  alias OpsCenter.Agent.DiscordNotifier
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.Incident
  alias OpsCenter.Domain.MaintenanceWindow
  alias OpsCenter.Insight.Calibration
  alias OpsCenter.Monitoring.SliWindow

  require Ash.Query
  require Logger

  @slo_targets %{
    health_check: {"B — Replica health", 0.99},
    resource_metrics: {"F — Backup RPO", 1.0},
    reconciler: {"D — Reconciler liveness", 0.995},
    database_replication: {"E — DB write availability", 0.999},
    public_availability: {"A — Public availability", 0.995}
  }

  @impl Oban.Worker
  def perform(_job) do
    if OpsCenter.Monitoring.LeaderElection.leader?() do
      report = build_report()
      DiscordNotifier.notify_noise_report(report)

      # B-2483: the weekly calibration rides the same cron — the report gets
      # the disposition × score section, and any recommendation is FILED as a
      # `scorer-calibration` ticket (deduped on the open one). Never
      # auto-applied.
      filed = Calibration.file()
      if filed != [], do: Logger.info("WeeklyNoiseReport: calibration filed #{inspect(filed)}")

      Logger.info("WeeklyNoiseReport: emitted noise report")
    end

    :ok
  end

  defp build_report do
    since = DateTime.shift(DateTime.utc_now(), week: -1)

    top_rules = top_firing_rules(since)
    top_resolves = top_auto_resolves(since)
    attainment = sli_attainment()
    unreviewed = unreviewed_incidents()
    maintenance = maintenance_flagging(since)

    """
    ## Weekly Noise Report

    ### Top 5 Firing Rules
    #{format_rule_counts(top_rules)}

    ### Top 5 Fastest Auto-Resolves
    #{format_resolves(top_resolves)}

    ### 30-Day SLI Attainment
    #{format_attainment(attainment)}

    ### Unreviewed Incidents
    #{unreviewed}
    #{agent_writeups(since)}

    #{maintenance}

    #{since |> Calibration.report() |> Calibration.format()}

    _Generated #{DateTime.to_iso8601(DateTime.utc_now())}_
    """
  end

  defp top_firing_rules(since) do
    case Ash.read(Alert,
           authorize?: false,
           filter: [inserted_at: [gte: since]]
         ) do
      {:ok, alerts} ->
        alerts
        |> Enum.group_by(&get_in(&1.metadata, ["rule_module"]))
        |> Enum.map(fn {mod, list} -> {mod, length(list)} end)
        |> Enum.sort_by(fn {_, count} -> count end, :desc)
        |> Enum.take(5)

      _ ->
        []
    end
  end

  defp top_auto_resolves(since) do
    case Ash.read(Alert,
           authorize?: false,
           filter: [status: :resolved, resolved_at: [gte: since]]
         ) do
      {:ok, alerts} ->
        alerts
        |> Enum.filter(& &1.first_failed_at)
        |> Enum.map(fn a ->
          duration =
            DateTime.diff(a.resolved_at, a.first_failed_at, :second)

          {a, duration}
        end)
        |> Enum.sort_by(fn {_, dur} -> dur end, :asc)
        |> Enum.take(5)

      _ ->
        []
    end
  end

  defp sli_attainment do
    Enum.map(SliWindow.slis(), fn sli ->
      {label, target} = Map.get(@slo_targets, sli, {to_string(sli), 0.995})

      scopes = SliWindow.all_scopes(sli)

      case scopes do
        [] ->
          {label, target, nil, 0}

        _ ->
          {total_good, total_events} =
            Enum.reduce(scopes, {0, 0}, fn {_scope, g, t}, {ga, ta} -> {ga + g, ta + t} end)

          attainment = if total_events > 0, do: total_good / total_events
          {label, target, attainment, length(scopes)}
      end
    end)
  end

  defp unreviewed_incidents do
    case Ash.read(Incident, action: :unreviewed, authorize?: false) do
      {:ok, rows} -> length(rows)
      _ -> 0
    end
  end

  # Gate B spot-check surface: every agent-authored write-up published this
  # week (direct publishes included), so a human can skim what the reviewer
  # shipped without a human in the loop.
  defp agent_writeups(since) do
    rows =
      Incident
      |> Ash.Query.filter(status == :published and reviewed_by_kind == :agent and published_at >= ^since)
      |> Ash.Query.sort(published_at: :desc)
      |> Ash.Query.limit(20)
      |> Ash.read!(authorize?: false)

    if rows == [] do
      ""
    else
      lines =
        Enum.map_join(rows, "\n", fn row ->
          direct =
            if row.publisher_user_id == row.reviewed_by_user_id,
              do: "direct agent publish",
              else: "human-published shadow"

          "- #{row.series_key || row.id} (#{direct}, #{format_dt(row.published_at)})"
        end)

      "\n### Agent-Authored Incidents Published This Week\n#{lines}"
    end
  end

  defp format_dt(nil), do: "unknown time"
  defp format_dt(dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")

  defp maintenance_flagging(since) do
    week_minutes = 7 * 24 * 60

    case Ash.read(MaintenanceWindow, authorize?: false) do
      {:ok, windows} ->
        flagged =
          windows
          |> Enum.filter(fn w ->
            w.status == :in_progress or
              (w.scheduled_at && DateTime.compare(w.scheduled_at, since) != :lt)
          end)
          |> Enum.map(fn w ->
            dur = w.duration_minutes || 60
            pct = Float.round(dur / week_minutes * 100, 1)
            {w, pct}
          end)
          |> Enum.filter(fn {_, pct} -> pct > 10 end)

        if flagged == [] do
          ""
        else
          lines =
            Enum.map_join(flagged, "\n", fn {w, pct} ->
              "- #{w.reason || "unnamed"}: #{pct}% of window (#{w.duration_minutes}m)"
            end)

          "### Maintenance Windows (>10% of week)\n#{lines}"
        end

      _ ->
        ""
    end
  end

  defp format_rule_counts([]), do: "_No alerts fired this week._"

  defp format_rule_counts(rules) do
    Enum.map_join(rules, "\n", fn {mod, count} ->
      mod_str = mod || "unknown"
      "- #{mod_str}: #{count} firings"
    end)
  end

  defp format_resolves([]), do: "_No auto-resolves this week._"

  defp format_resolves(resolves) do
    Enum.map_join(resolves, "\n", fn {alert, seconds} ->
      mins = div(seconds, 60)
      secs = rem(seconds, 60)
      "- #{alert.service_name}: #{mins}m #{secs}s"
    end)
  end

  defp format_attainment(rates) do
    Enum.map_join(rates, "\n", fn {label, target, attainment, scope_count} ->
      pct = if attainment, do: "#{Float.round(attainment * 100, 2)}%", else: "no data"
      status = if attainment && attainment >= target, do: "✓", else: "✗"

      "- #{status} #{label}: #{pct} (target #{Float.round(target * 100, 2)}%, #{scope_count} scope(s))"
    end)
  end
end
