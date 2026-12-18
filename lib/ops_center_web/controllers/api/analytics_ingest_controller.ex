defmodule OpsCenterWeb.Api.AnalyticsIngestController do
  @moduledoc """
  B-3261: `POST /api/internal/analytics` — the campaign event transport.

  Apps push versioned aggregates here; the grant supplies project identity, so
  a payload cannot name another project. Events are upserted on
  `(source, source_ref)`, so a retry or a redelivered webhook cannot double a
  count. Unknown keys are ignored. The whole batch is validated before any row
  is written, so a bad event never half-stores a push.

  The heartbeat is deliberately untouched: it is liveness-critical and must
  stay small (B-201/B-284).
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.Campaigns
  alias OpsCenter.Domain.Campaign
  alias OpsCenter.Domain.CampaignEvent

  require Ash.Query
  require Logger

  @max_events 100

  def create(conn, _params) do
    with {:ok, grant} <- require_grant(conn),
         :ok <- require_capability(grant),
         {:ok, campaign_slug, raw_events} <- validate(conn.body_params),
         {:ok, campaign} <- find_campaign(campaign_slug, grant),
         {:ok, events} <- normalize_events(raw_events, campaign, grant),
         {:ok, stored} <- store(events) do
      conn
      |> put_status(202)
      |> json(%{ok: true, stored: stored})
    else
      {:error, status, reason} ->
        conn |> put_status(status) |> json(%{ok: false, error: reason})

      {:error, reason} ->
        Logger.warning("AnalyticsIngest: store failed: #{inspect(reason)}")
        conn |> put_status(500) |> json(%{ok: false, error: "store_failed"})
    end
  end

  defp require_grant(conn) do
    case conn.assigns[:internal_grant] do
      nil -> {:error, 403, "grant_required"}
      grant -> {:ok, grant}
    end
  end

  defp require_capability(%{grant_type: :runtime_heartbeat, capabilities: caps, slug: slug}) when is_binary(slug) do
    if :heartbeat_write in (caps || []), do: :ok, else: {:error, 403, "missing_capability"}
  end

  defp require_capability(_grant), do: {:error, 403, "not_a_runtime_grant"}

  defp validate(%{"version" => 1, "campaign_slug" => slug, "events" => events})
       when is_binary(slug) and is_list(events) and length(events) <= @max_events do
    {:ok, slug, events}
  end

  defp validate(_payload), do: {:error, 422, "invalid_payload"}

  defp find_campaign(slug, grant) do
    # authz: internal API, caller is a runtime capability grant; project checked against the grant
    case Campaign |> Ash.Query.filter(slug == ^slug) |> Ash.read_one!(authorize?: false) do
      nil -> {:error, 404, "campaign_not_found"}
      campaign when campaign.project_slug != grant.slug -> {:error, 403, "project_mismatch"}
      campaign -> {:ok, campaign}
    end
  end

  defp normalize_events(events, campaign, grant) do
    events
    |> Enum.reduce_while({:ok, []}, fn event, {:ok, acc} ->
      case normalize_event(event, campaign, grant) do
        {:ok, attrs} -> {:cont, {:ok, [attrs | acc]}}
        {:error, status, reason} -> {:halt, {:error, status, reason}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp normalize_event(event, campaign, grant) when is_map(event) do
    source_ref = Map.get(event, "source_ref")

    with true <- is_binary(source_ref) and source_ref != "",
         {:ok, source} <- enum_atom(Map.get(event, "source"), CampaignEvent.sources()),
         {:ok, attrs} <- optional_enums(event) do
      attrs
      |> Map.merge(%{
        campaign_id: campaign.id,
        project_slug: grant.slug,
        server_name: grant.server_name,
        placement_name: grant.placement_name,
        source: source,
        source_ref: source_ref
      })
      |> Map.merge(value_attr(event))
      |> Map.merge(time_attr(event, "occurred_at", :occurred_at))
      |> Map.merge(time_attr(event, "bucket", :bucket))
      |> Map.put(:payload, Map.get(event, "payload") || %{})
      |> then(&{:ok, &1})
    else
      _ -> {:error, 422, "invalid_payload"}
    end
  end

  defp normalize_event(_event, _campaign, _grant), do: {:error, 422, "invalid_payload"}

  defp optional_enums(event) do
    with {:ok, grain} <- optional_atom(event, "grain", CampaignEvent.grains()),
         {:ok, class} <- optional_atom(event, "class", CampaignEvent.classes()),
         {:ok, value_kind} <- optional_atom(event, "value_kind", CampaignEvent.value_kinds()),
         {:ok, trust} <- optional_atom(event, "trust", CampaignEvent.trusts()) do
      {:ok,
       compact(%{
         grain: grain,
         class: class,
         value_kind: value_kind,
         trust: trust,
         metric_key: Map.get(event, "metric_key"),
         route: Map.get(event, "route"),
         referrer_host: Map.get(event, "referrer_host"),
         country: Map.get(event, "country"),
         status_mix: Map.get(event, "status_mix") || %{},
         p95_ms: Map.get(event, "p95_ms"),
         artifact_hash: Map.get(event, "artifact_hash"),
         desired_version: Map.get(event, "desired_version"),
         source_ref_git: Map.get(event, "source_ref_git"),
         salt_day: Map.get(event, "salt_day"),
         campaign_variant: Map.get(event, "campaign_variant")
       })}
    end
  end

  defp compact(map), do: map |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()

  defp optional_atom(event, key, allowed) do
    case Map.get(event, key) do
      nil -> {:ok, nil}
      value -> enum_atom(value, allowed)
    end
  end

  defp enum_atom(value, allowed) when is_binary(value) do
    strings = Enum.map(allowed, &Atom.to_string/1)

    if value in strings do
      {:ok, String.to_existing_atom(value)}
    else
      {:error, 422, "invalid_payload"}
    end
  end

  defp enum_atom(value, allowed) when is_atom(value) do
    if value in allowed, do: {:ok, value}, else: {:error, 422, "invalid_payload"}
  end

  defp enum_atom(_value, _allowed), do: {:error, 422, "invalid_payload"}

  defp value_attr(event) do
    case Map.get(event, "value") do
      nil -> %{}
      value -> %{value: Decimal.new(to_string(value))}
    end
  rescue
    _ -> %{}
  end

  defp time_attr(event, key, assign) do
    case Map.get(event, key) do
      nil ->
        %{}

      value ->
        case DateTime.from_iso8601(to_string(value)) do
          {:ok, datetime, _offset} -> %{assign => datetime}
          _ -> %{}
        end
    end
  end

  defp store(events) do
    Enum.reduce_while(events, {:ok, 0}, fn attrs, {:ok, count} ->
      case Campaigns.emit_event(attrs) do
        {:ok, _event} -> {:cont, {:ok, count + 1}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
