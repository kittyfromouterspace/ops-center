defmodule OpsCenter.Campaigns do
  @moduledoc """
  Write and read surface for campaigns (B-3260).

  Every mutation uses `authorize?: false`: the caller is either an internal
  system job or an operator already authorized by the LiveView/API layer.
  Stage transitions go through `OpsCenter.Campaigns.Stages.next/3`, and every
  transition appends a `CampaignActivity` row. Events are upserted on
  `(source, source_ref)` so redelivery is harmless.
  """

  alias OpsCenter.Campaigns.Stages
  alias OpsCenter.Domain.Campaign
  alias OpsCenter.Domain.CampaignActivity
  alias OpsCenter.Domain.CampaignEvent

  require Ash.Query

  @opts [authorize?: false]

  @doc """
  List non-retired campaigns, optionally for one project.

  With `actor:` (B-5398), only campaigns of missions the actor may see
  (`OpsCenter.Access.accessible_slugs/1`): every campaign for a fleet
  operator, their own missions' for anyone else. Without it the list is
  unscoped, for system callers that scope by `project_slug` themselves.
  """
  def list_campaigns(opts \\ []) do
    query =
      Campaign
      |> Ash.Query.filter(is_nil(deleted_at))
      |> maybe_filter_project(opts[:project_slug])

    query
    |> Ash.read!(@opts)
    |> scope_to(Keyword.fetch(opts, :actor))
  end

  defp scope_to(campaigns, :error), do: campaigns

  defp scope_to(campaigns, {:ok, actor}) do
    case OpsCenter.Access.accessible_slugs(actor) do
      :all -> campaigns
      slugs -> Enum.filter(campaigns, &MapSet.member?(slugs, &1.project_slug))
    end
  end

  def get_campaign(id), do: Ash.get(Campaign, id, @opts)
  def get_campaign!(id), do: Ash.get!(Campaign, id, @opts)

  @doc "Create a campaign and record the `:filed` activity row."
  def create_campaign(attrs) when is_map(attrs) do
    attrs = Map.put_new(attrs, :stage_entered_at, DateTime.utc_now())

    with {:ok, campaign} <- Ash.create(Campaign, attrs, @opts),
         {:ok, _activity} <-
           append_activity(campaign, :filed, nil, campaign.stage,
             summary: "campaign filed",
             metadata: %{project_slug: campaign.project_slug}
           ) do
      {:ok, campaign}
    end
  end

  @doc """
  Attempt a validated stage transition. Returns `{:ok, campaign}` or an error
  from `Stages.next/3`. Both outcomes are recorded in the audit trail.
  """
  def advance(campaign, to_stage, context \\ %{}) do
    from_stage = campaign.stage

    with {:ok, _} <-
           Stages.next(
             from_stage,
             to_stage,
             Map.put(context, :mode, context[:mode] || campaign.mode)
           ),
         {:ok, updated} <-
           Ash.update(
             campaign,
             %{stage: to_stage, stage_entered_at: DateTime.utc_now()},
             @opts ++ [action: :update]
           ),
         {:ok, _activity} <-
           append_activity(updated, :stage_changed, from_stage, to_stage,
             summary: "#{from_stage} -> #{to_stage}",
             metadata: %{actor_class: Atom.to_string(context[:actor_class] || :system)}
           ) do
      {:ok, updated}
    end
  end

  @doc "Agent or human pause. Resuming is deliberately a separate, human-only call."
  def pause(campaign, actor_class, reason \\ nil) do
    if Stages.can_pause?(actor_class) do
      with {:ok, updated} <-
             Ash.update(
               campaign,
               %{paused: true, paused_at: DateTime.utc_now()},
               @opts ++ [action: :update]
             ),
           {:ok, _} <-
             append_activity(updated, :paused, campaign.stage, campaign.stage,
               summary: reason || "campaign paused",
               metadata: %{actor_class: Atom.to_string(actor_class)}
             ) do
        {:ok, updated}
      end
    else
      {:error, :pause_not_allowed}
    end
  end

  def resume(campaign, actor_class) do
    if Stages.can_resume?(actor_class) do
      with {:ok, updated} <-
             Ash.update(campaign, %{paused: false, paused_at: nil}, @opts ++ [action: :update]),
           {:ok, _} <-
             append_activity(updated, :resumed, campaign.stage, campaign.stage,
               summary: "campaign resumed",
               metadata: %{actor_class: Atom.to_string(actor_class)}
             ) do
        {:ok, updated}
      end
    else
      {:error, :human_resume_required}
    end
  end

  @doc "Bind a forge approval to the exact payload that was approved."
  def record_approval(campaign, approval_id, payload_hash, actor_email) do
    with {:ok, updated} <-
           Ash.update(campaign, %{approval_id: approval_id}, @opts ++ [action: :update]),
         {:ok, _} <-
           append_activity(updated, :approved, campaign.stage, campaign.stage,
             summary: "approval bound to #{String.slice(payload_hash, 0, 12)}",
             metadata: %{payload_hash: payload_hash, actor_email: actor_email}
           ) do
      {:ok, updated}
    end
  end

  @doc "Record a forge gate notification as an activity row."
  def record_forge_notice(campaign, summary, metadata) do
    append_activity(campaign, :event_recorded, campaign.stage, campaign.stage,
      summary: summary,
      metadata: metadata
    )
  end

  @doc "Record a human verdict against cited signals; the last gate to graduation."
  def record_verdict(campaign, actor_class, summary, signals, actor_email \\ nil) do
    if Stages.can_resume?(actor_class) do
      append_activity(campaign, :verdict, campaign.stage, campaign.stage,
        summary: summary,
        metadata: %{
          signals: signals,
          actor_class: Atom.to_string(actor_class),
          actor_email: actor_email
        }
      )
    else
      {:error, :human_verdict_required}
    end
  end

  @doc "Upsert one observation. Redelivery of the same `(source, source_ref)` is a no-op."
  def emit_event(attrs) when is_map(attrs) do
    attrs = normalize_event(attrs)

    Ash.create(CampaignEvent, attrs,
      authorize?: false,
      upsert?: true,
      upsert_identity: :unique_source_ref
    )
  end

  @doc "Activities and events for a campaign, newest first. The timeline uses this."
  def timeline(campaign_id) do
    activities = CampaignActivity.for_campaign!(campaign_id, @opts)
    events = CampaignEvent.for_campaign!(campaign_id, @opts)

    activities
    |> Enum.map(&Map.from_struct/1)
    |> Enum.map(&Map.put(&1, :kind, :activity))
    |> Enum.concat(
      events
      |> Enum.map(&Map.from_struct/1)
      |> Enum.map(&Map.put(&1, :kind, :event))
    )
    |> Enum.sort_by(& &1.inserted_at, :desc)
  end

  defp append_activity(campaign, action, from_stage, to_stage, extra) do
    attrs =
      Map.merge(
        %{
          campaign_id: campaign.id,
          action: action,
          from_stage: from_stage,
          to_stage: to_stage,
          actor_email: campaign.actor_email
        },
        Map.new(extra)
      )

    CampaignActivity.create(attrs, @opts)
  end

  defp maybe_filter_project(query, nil), do: query

  defp maybe_filter_project(query, project_slug), do: Ash.Query.filter(query, project_slug == ^project_slug)

  defp normalize_event(attrs) do
    attrs
    |> Map.take([
      :campaign_id,
      :source,
      :source_ref,
      :occurred_at,
      :bucket,
      :grain,
      :class,
      :salt_day,
      :project_slug,
      :domain,
      :route,
      :referrer_host,
      :country,
      :status_mix,
      :p95_ms,
      :artifact_hash,
      :desired_version,
      :source_ref_git,
      :placement_name,
      :server_name,
      :campaign_variant,
      :metric_key,
      :value,
      :value_kind,
      :trust,
      :payload
    ])
    |> Map.put_new(:occurred_at, DateTime.utc_now())
    |> Map.put_new(:project_slug, attrs[:project_slug] || "ops_center")
    |> Map.update(:payload, %{}, &sanitize_payload/1)
  end

  @identity_keys [
    "ip",
    "ip_address",
    "remote_ip",
    "user_agent",
    "ua",
    "user_id",
    "email",
    "visitor_hash",
    "client_hash",
    "salt"
  ]

  defp sanitize_payload(payload) when is_map(payload) do
    Enum.reduce(payload, %{}, fn {key, value}, acc ->
      if to_string(key) in @identity_keys do
        acc
      else
        Map.put(acc, key, sanitize_value(value))
      end
    end)
  end

  defp sanitize_payload(other), do: other

  defp sanitize_value(value) when is_map(value), do: sanitize_payload(value)
  defp sanitize_value(value) when is_list(value), do: Enum.map(value, &sanitize_value/1)
  defp sanitize_value(value), do: value
end
