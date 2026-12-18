defmodule OpsCenter.Jobs.IncidentDraftWorker do
  @moduledoc """
  Assembles a draft post-mortem when an alert resolves.

  Gathers data we already store:
  - AlertNotification rows (timeline)
  - ReconcilerDecision rows in [opened_at, resolved_at] for the scope
  - PeerHealth snapshots (flap log)

  Output is markdown dropped into Incident.draft_markdown — never
  auto-published. The operator reviews and edits on `/incidents/:id`.
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertNotification
  alias OpsCenter.Domain.Incident
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Incidents
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query
  require Logger

  @impl Oban.Worker
  def perform(%{args: %{"alert_id" => alert_id}}) do
    case fetch_alert(alert_id) do
      {:ok, alert} -> create_incident(alert)
      _ -> :ok
    end
  end

  defp fetch_alert(alert_id) do
    case Alert.get(alert_id, authorize?: false) do
      # Alert.get/2 (get_by: [:id]) returns {:ok, alert}; the bare struct and
      # nil cases are kept for older Ash code-interface shapes. Before this,
      # the tuple fell through to the catch-all and the worker crashed with
      # BadMapError before it could ever create the incident draft.
      {:ok, %Alert{} = alert} ->
        {:ok, alert}

      %Alert{} = alert ->
        {:ok, alert}

      _ ->
        Logger.warning("IncidentDraftWorker: alert #{alert_id} not found")
        {:error, :not_found}
    end
  end

  defp create_incident(alert) do
    opened_at = alert.first_failed_at || alert.inserted_at
    resolved_at = alert.resolved_at || DateTime.utc_now()

    rule_module = get_in(alert.metadata, ["rule_module"])
    scope_key = alert.service_name
    series_key = Incidents.series_key(rule_module, scope_key)

    # One row per episode. An alert re-resolving inside the same episode
    # (same `first_failed_at`) is a flap, not a new incident; the first row
    # — draft, write-up or recurrence — already covers it. A genuinely new
    # episode has a new `opened_at`.
    case Incidents.episode_for(alert.id, opened_at) do
      {:ok, %Incident{} = incident} ->
        Logger.info(
          "IncidentDraftWorker: alert #{alert.id} already has incident #{incident.id} " <>
            "for episode #{DateTime.to_iso8601(opened_at)}; skipping duplicate"
        )

        {:ok, incident}

      {:ok, nil} ->
        case series_key && Incidents.anchor(series_key) do
          {:ok, %Incident{} = anchor} ->
            collapse_recurrence(alert, anchor, opened_at, resolved_at, series_key)

          # Incidents.anchor/1 collapses read errors to :none; the insert
          # path re-checks the anchor under the series advisory lock, so a
          # missed anchor here cannot strand a draft in an anchored series.
          _ ->
            insert_incident(
              alert,
              opened_at,
              resolved_at,
              rule_module,
              scope_key,
              series_key
            )
        end

      {:error, error} ->
        Logger.warning("IncidentDraftWorker: episode lookup failed: #{inspect(error)}")
        {:error, error}
    end
  end

  # Incident.severity_peak only allows :warning | :critical, but alerts also
  # carry :info (the dashboard tier). Map at the boundary instead of failing
  # validation on every info alert — and crashing the collapse path.
  defp severity_peak(alert) do
    if alert.severity == :info, do: :warning, else: alert.severity
  end

  # A series that already has a write-up (or a dismissal) does not queue a new
  # review item. The episode is still recorded — discarded on arrival and
  # linked to the anchor — and the anchor's recurrence counters move. No LLM,
  # no notification, no draft markdown to pay for.
  defp collapse_recurrence(alert, anchor, opened_at, resolved_at, series_key) do
    attrs = episode_attrs(alert, anchor, opened_at, resolved_at, series_key)

    case Incidents.collapse_recurrence(anchor, attrs) do
      {:ok, {:recorded, episode, updated_anchor}} ->
        Logger.info(
          "IncidentDraftWorker: alert #{alert.id} is recurrence " <>
            "##{updated_anchor.recurrence_count} of #{anchor.series_key}"
        )

        Broadcaster.broadcast(:incidents, %{
          incident_id: episode.id,
          alert_id: alert.id,
          project_id: episode.project_id
        })

        {:ok, episode}

      {:ok, {:existing, episode}} ->
        Logger.info("IncidentDraftWorker: alert #{alert.id} episode already recorded as #{episode.id}")

        {:ok, episode}

      {:error, {:anchor_moved, _status}} ->
        # The anchor was unpublished between our read and the lock; this is a
        # fresh draft again, not a recurrence.
        Logger.info("IncidentDraftWorker: alert #{alert.id} anchor moved; inserting a draft instead")

        insert_incident(
          alert,
          opened_at,
          resolved_at,
          anchor.rule_module,
          anchor.scope_key,
          series_key
        )

      {:error, reason} ->
        Logger.warning("IncidentDraftWorker: recurrence collapse failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp episode_attrs(alert, anchor, opened_at, resolved_at, series_key) do
    %{
      alert_id: alert.id,
      opened_at: opened_at,
      resolved_at: resolved_at,
      mttr_seconds: if(opened_at, do: DateTime.diff(resolved_at, opened_at, :second)),
      rule_module: get_in(alert.metadata, ["rule_module"]),
      scope_key: alert.service_name,
      series_key: series_key,
      severity_peak: severity_peak(alert),
      project_id: alert.project_id,
      category: Map.get(alert, :category),
      superseded_by_id: anchor.id
    }
  end

  defp insert_incident(alert, opened_at, resolved_at, rule_module, scope_key, series_key) do
    mttr =
      if opened_at do
        DateTime.diff(resolved_at, opened_at, :second)
      end

    draft = build_draft(alert, opened_at, resolved_at)

    attrs = %{
      alert_id: alert.id,
      opened_at: opened_at,
      resolved_at: resolved_at,
      mttr_seconds: mttr,
      rule_module: rule_module,
      scope_key: scope_key,
      series_key: series_key,
      severity_peak: severity_peak(alert),
      draft_markdown: draft,
      project_id: alert.project_id,
      category: Map.get(alert, :category)
    }

    # Re-check the anchor under the series lock: a publish landing between
    # the caller's anchor read and this insert would otherwise strand a live
    # draft inside an anchored series (hidden from the queue, unreviewable).
    result =
      if series_key do
        Incidents.with_series_lock(series_key, fn ->
          case Incidents.anchor(series_key) do
            {:ok, %Incident{} = anchor} ->
              OpsCenter.Repo.rollback({:anchor_appeared, anchor})

            _ ->
              case Incident.create(attrs, authorize?: false) do
                {:ok, incident} -> incident
                {:error, error} -> OpsCenter.Repo.rollback({:create_failed, error})
              end
          end
        end)
      else
        case Incident.create(attrs, authorize?: false) do
          {:ok, incident} -> {:ok, incident}
          {:error, error} -> {:error, {:create_failed, error}}
        end
      end

    case result do
      {:ok, %Incident{} = incident} ->
        Logger.info("IncidentDraftWorker: created draft for alert #{alert.id}")

        # B-3024: incidents are fleet-wide. There was no broadcast on this
        # write path before — auto-created drafts were invisible to sockets.
        Broadcaster.broadcast(:incidents, %{
          incident_id: incident.id,
          alert_id: alert.id,
          project_id: incident.project_id
        })

        {:ok, incident}

      {:error, {:anchor_appeared, %Incident{} = anchor}} ->
        collapse_recurrence(alert, anchor, opened_at, resolved_at, series_key)

      {:error, {:create_failed, reason}} ->
        # A concurrent resolve can win the race between the read above and this
        # insert; the partial unique index is the authority. Re-read before
        # reporting a failure — the desired row may already exist.
        case Incidents.episode_for(alert.id, opened_at) do
          {:ok, %Incident{} = existing} ->
            Logger.info("IncidentDraftWorker: alert #{alert.id} draft #{existing.id} won the insert race")

            {:ok, existing}

          _ ->
            Logger.warning("IncidentDraftWorker: failed to create incident: #{inspect(reason)}")
            {:error, reason}
        end

      {:error, reason} ->
        Logger.warning("IncidentDraftWorker: failed to create incident: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp build_draft(alert, opened_at, resolved_at) do
    notifications = fetch_notifications(alert.id)
    decisions = fetch_scoped_decisions(alert, opened_at, resolved_at)

    timeline = format_timeline(notifications)
    decision_log = format_decisions(decisions)

    """
    # Incident: #{alert.service_name} — #{alert.alert_type}

    **Severity:** #{alert.severity}
    **Duration:** #{format_duration(opened_at, resolved_at)}
    **MTTR:** #{mttr_seconds(opened_at, resolved_at)} seconds

    ## Timeline

    #{timeline}

    ## Reconciler Decisions

    #{decision_log}

    ## Metadata

    ```json
    #{Jason.encode!(alert.metadata, pretty: true)}
    ```

    ---
    _Draft auto-generated on #{DateTime.to_iso8601(DateTime.utc_now())}_
    """
  end

  defp fetch_notifications(alert_id) do
    case Ash.read(AlertNotification,
           authorize?: false,
           filter: [alert_id: alert_id],
           sort: [inserted_at: :asc]
         ) do
      {:ok, rows} -> rows
      _ -> []
    end
  end

  defp fetch_scoped_decisions(alert, opened_at, _resolved_at) do
    project_id = resolve_project_id(alert)

    query =
      ReconcilerDecision
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(10)

    query =
      if opened_at do
        Ash.Query.filter(query, inserted_at >= ^opened_at)
      else
        query
      end

    query =
      if project_id do
        Ash.Query.filter(query, project_id == ^project_id)
      else
        query
      end

    case Ash.read(query, authorize?: false) do
      {:ok, rows} -> rows
      _ -> []
    end
  end

  defp resolve_project_id(alert) do
    case get_in(alert.metadata, ["project_slug"]) do
      nil ->
        nil

      slug ->
        case Ash.read(Project, action: :by_slug, arguments: %{slug: slug}, authorize?: false) do
          {:ok, [project]} -> project.id
          _ -> nil
        end
    end
  end

  defp format_timeline([]), do: "_No notifications recorded._"

  defp format_timeline(notifications) do
    Enum.map_join(notifications, "\n", fn n ->
      time = DateTime.to_iso8601(n.inserted_at)
      "- #{time}: #{n.notification_type} via #{n.channel}"
    end)
  end

  defp format_decisions([]), do: "_No reconciler decisions recorded._"

  defp format_decisions(decisions) do
    Enum.map_join(decisions, "\n", fn d ->
      time = DateTime.to_iso8601(d.inserted_at)
      "- #{time}: #{d.decision} (project=#{d.project_id}, server=#{d.server_id})"
    end)
  end

  defp format_duration(nil, _), do: "unknown"
  defp format_duration(_, nil), do: "unknown"

  defp format_duration(started, ended) do
    secs = DateTime.diff(ended, started, :second)
    mins = div(secs, 60)
    rem_secs = rem(secs, 60)
    "#{mins}m #{rem_secs}s"
  end

  defp mttr_seconds(nil, _), do: "unknown"
  defp mttr_seconds(_, nil), do: "unknown"

  defp mttr_seconds(started, ended) do
    DateTime.diff(ended, started, :second)
  end
end
