defmodule OpsCenter.Monitoring.Rules.MeiliServingStale do
  @moduledoc """
  The serving Meili corpus has gone stale relative to the builder (B-454).

  Under the sharded build→serve cadence a serving host's live dataset only
  advances when a transport ship lands AND activation promotes it — its
  `adopted_hwm` is the ms-epoch of the snapshot it serves. When shipping starves
  (the pre-B-454 steady state: a continuously-indexing builder held the gate at
  `:busy` and every quiesce timed out), that hwm just ages, invisibly: search
  keeps answering, only with old data. This rule makes the starvation loud.

  ## Detection

  Reads `IndexReplicaState` (fed by `MeilisearchSyncCheck` every 15 min, which
  since B-454 records the transport topology: the `:build` row + per-serving-host
  `received_hwm`/`adopted_hwm`). A serving row breaches when its `adopted_hwm`
  is older than the threshold (warn 8h / critical 24h — generous multiples of
  the 2h force-ship budget, so this only fires when the B-454 force path itself
  is failing) AND the builder is plausibly ahead (`:build` row indexing, or its
  doc count or facet digest DIFFERS from the serving row's — B-3510: a builder
  that shrank is ahead too; a MISSING build row counts as ahead — fail visible).
  A serving row with no `adopted_hwm` yet is skipped (pre-cutover / feed gap —
  `/drift` shows that hole; alerting on absent data would false-positive every
  fresh deploy).

  ## Scope

  Per serving host (`scope_key` = server name). Notify tier — starvation gives
  hours of lead time; the remediation is an operator investigation, not a page.
  Ships in shadow until graduated.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.IndexReplicaState
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :converger,
      action: nil,
      note: "MeiliReplicationTick force-ships past the staleness budget (B-454/B-460)."
    }

  @warn_h 8
  @crit_h 24

  @impl true
  def runbook_path, do: "meili-auto-sync.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2026-07-10 00:00:00Z]

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "A serving host's activated Meili snapshot is hours older than the builder. " <>
      "Check MeiliReplicationTick[transport] logs: steady `:busy` or `:no_change` past " <>
      "the staleness budget means the B-454/B-460 force-ship is not landing (quiesce " <>
      "failing on the build VM? cooldown after a failed cycle? — `:no_change` while " <>
      "build_doc_count > serving is the B-460 inverted-uid signature); " <>
      "`{:wait, {:awaiting_transport, _}}` on [activate] means bytes shipped but " <>
      "activation is stuck. Runbook: meili-auto-sync.md."
  end

  @impl true
  def evaluate do
    case safe_read(IndexReplicaState) do
      {:ok, rows} -> findings_for(rows, DateTime.utc_now())
      _ -> []
    end
  end

  @doc """
  Pure decision core over the `IndexReplicaState` rows (public for testing).
  Returns one finding per breaching serving host.
  """
  def findings_for(rows, now) do
    build = Enum.find(rows, &(&1.meili_role == :build))
    now_ms = DateTime.to_unix(now, :millisecond)

    for row <- rows,
        row.meili_role == :serving,
        is_binary(row.adopted_hwm),
        {:ok, age_h} <- [adopted_age_h(row.adopted_hwm, now_ms)],
        age_h > @warn_h,
        builder_ahead?(build, row) do
      severity = if age_h > @crit_h, do: :critical, else: :warning

      %Finding{
        rule_module: __MODULE__,
        scope_key: row.server_name,
        severity: severity,
        message:
          "Meili serving corpus stale on #{row.server_name}: activated snapshot is " <>
            "#{Float.round(age_h, 1)}h old (warning > #{@warn_h}h, critical > #{@crit_h}h) " <>
            "while the builder is ahead — transport/activation starved",
        metadata: %{
          "server" => row.server_name,
          "adopted_hwm" => row.adopted_hwm,
          "age_hours" => Float.round(age_h, 1),
          "received_hwm" => row.received_hwm,
          "doc_count" => row.doc_count,
          "build_doc_count" => build && build.doc_count,
          "build_is_indexing" => build && build.is_indexing,
          "warn_threshold_h" => @warn_h,
          "crit_threshold_h" => @crit_h
        }
      }
    end
  end

  defp adopted_age_h(hwm, now_ms) do
    case Integer.parse(hwm) do
      {ms, ""} -> {:ok, (now_ms - ms) / 3_600_000}
      # A non-numeric hwm predates the ms-epoch snapshot naming — treat as
      # arbitrarily old (a finite float so message formatting stays total).
      _ -> {:ok, 1.0e6}
    end
  end

  # No build row = the feed is dark or the builder is gone — fail VISIBLE (treat
  # as ahead) rather than suppress the staleness signal.
  defp builder_ahead?(nil, _row), do: true

  # B-3510: "ahead" means DIFFERENT, not bigger. The builder can shrink: on
  # 2026-12-08 the legacy-index deletes took it from 154M to ~89M docs while
  # several hosts still served a 46 h old corpus, and `>` read that as "nothing to
  # ship" and resolved the alert mid-outage. Any doc-count or facet difference
  # is content the serving hosts do not have.
  defp builder_ahead?(build, row) do
    build.is_indexing or (build.doc_count || 0) != (row.doc_count || 0) or
      digest_differs?(Map.get(build, :facet_digest), Map.get(row, :facet_digest))
  end

  defp digest_differs?(a, b) when is_map(a) and is_map(b) and map_size(a) > 0 and map_size(b) > 0, do: a != b

  defp digest_differs?(_, _), do: false
end
