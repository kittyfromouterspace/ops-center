defmodule OpsCenter.Campaigns.Approvals do
  @moduledoc """
  Forge approval linkage for campaigns (B-3263).

  There is no forge job-enqueue API. A campaign therefore registers the forge
  identifiers it was created with and reconciles state from the four read
  calls the client already has: `gate_cards/1`, `gate_history/1`, `pulse/1` and
  `resolve_gate/3`. This module uses only the first two; resolution stays a
  human action in the phone controller.

  The approval is bound to a digest of the exact payload that was approved, so
  an approve-one-execute-another swap is rejected at execution time.
  """

  alias OpsCenter.Campaigns
  alias OpsCenter.Domain.Campaign
  alias OpsCenter.Integrations.CodingAgent, as: Client

  require Ash.Query

  @doc "Canonical sha256 of a payload, lower-case hex."
  def payload_digest(payload) do
    payload
    |> canonicalize()
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc """
  Reconcile a campaign's approval state from the existing forge reads.

  Both calls are best-effort: an upstream error degrades to `{:error, reason}`
  and leaves the campaign unchanged.
  """
  def reconcile(campaign, authorization \\ nil) do
    with {:ok, cards} <- Client.gate_cards(authorization),
         {:ok, history} <- Client.gate_history(authorization) do
      {:ok, summarize(campaign, cards, history)}
    end
  end

  @doc "Pure view of approval state from cards plus decided history."
  def summarize(campaign, cards, history) do
    card = Enum.find(cards || [], &matches?(&1, campaign))
    decided = Enum.find(history || [], &matches?(&1, campaign))

    %{
      state: state(card, decided),
      approval_id: field(card || decided, "approval_id") || campaign.approval_id,
      session_id: field(card || decided, "session_id") || campaign.session_id,
      decision: field(decided, "decision") || field(card, "decision"),
      actor: field(decided, "actor") || field(card, "actor"),
      reason: field(decided, "reason"),
      expires_at: field(card, "expires_at"),
      preview: field(card, "preview")
    }
  end

  @doc """
  Bind an approval to a payload only when the caller's approved hash matches
  the recomputed digest. Returns `{:error, :payload_hash_mismatch}` otherwise.
  """
  def bind(campaign, approval_id, payload, approved_payload_hash, actor_class, actor_email) do
    digest = payload_digest(payload)

    cond do
      actor_class != :human ->
        {:error, :human_approval_required}

      digest != approved_payload_hash ->
        {:error, :payload_hash_mismatch}

      true ->
        Campaigns.record_approval(campaign, approval_id, digest, actor_email)
    end
  end

  @doc """
  Ingest the forge's `POST /api/approvals/notify` body into the campaign
  approval lane. Unknown sessions are skipped; redelivery is deduplicated by a
  stable `source_ref`.
  """
  def ingest_notify(%{"session_id" => session_id} = params) when is_binary(session_id) do
    case find_campaign(session_id) do
      nil ->
        {:ok, :skipped}

      campaign ->
        ref = notification_ref(session_id, params)
        title = Map.get(params, "title", "forge gate")

        with {:ok, _event} <-
               Campaigns.emit_event(%{
                 campaign_id: campaign.id,
                 source: :forge,
                 source_ref: ref,
                 project_slug: campaign.project_slug,
                 metric_key: "approval_notify",
                 value: Decimal.new("1"),
                 value_kind: :count,
                 payload: %{title: title, body: Map.get(params, "body", "")}
               }),
             {:ok, _activity} <-
               Campaigns.record_forge_notice(campaign, title, %{
                 session_id: session_id,
                 source_ref: ref
               }) do
          {:ok, :recorded}
        end
    end
  end

  def ingest_notify(_params), do: {:ok, :skipped}

  defp find_campaign(session_id) do
    Campaign
    |> Ash.Query.filter(session_id == ^session_id)
    |> Ash.read_one!(authorize?: false)
  end

  defp notification_ref(session_id, params) do
    body = "#{Map.get(params, "title", "")}:#{Map.get(params, "body", "")}"

    "notify:#{session_id}:#{:sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower) |> String.slice(0, 16)}"
  end

  defp state(card, _decided) when is_map(card), do: :pending

  defp state(_card, decided) when is_map(decided) do
    case field(decided, "decision") || field(decided, :decision) do
      "approved" -> :approved
      "denied" -> :denied
      nil -> :decided
      other -> other
    end
  end

  defp state(_card, _decided), do: :none

  defp matches?(row, campaign) do
    field(row, "session_id") == campaign.session_id or
      field(row, "approval_id") == campaign.approval_id
  end

  defp field(nil, _key), do: nil
  defp field(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, atom_key(key))

  defp atom_key("approval_id"), do: :approval_id
  defp atom_key("session_id"), do: :session_id
  defp atom_key("decision"), do: :decision
  defp atom_key("actor"), do: :actor
  defp atom_key("reason"), do: :reason
  defp atom_key("expires_at"), do: :expires_at
  defp atom_key("preview"), do: :preview
  defp atom_key(_), do: nil

  defp canonicalize(value) when is_map(value) do
    value
    |> Enum.map(fn {key, nested} -> {to_string(key), canonicalize(nested)} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Map.new()
  end

  defp canonicalize(value) when is_list(value), do: Enum.map(value, &canonicalize/1)
  defp canonicalize(value), do: value
end
