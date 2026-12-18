defmodule OpsCenter.Monitoring.Rules.MeilisearchSyncLag do
  @moduledoc """
  Detects Meilisearch sync lag between an old host (writer) and an old host (rsync target).

  Server1 is the primary writer. Server2's data is synced every 30 minutes via rsync.
  If an old host's document count trails an old host by more than a threshold, something is
  wrong: the rsync cron may have failed, the container on an old host may be sick, or
  network issues may prevent the sync.

  ## Detection

  Detection is out-of-band — done by `OpsCenter.Jobs.MeilisearchSyncCheck` via
  direct HTTP probes to both Meilisearch instances every 15 minutes, not on the
  1-minute `MonitoringTick`. This rule module exists to provide the `runbook_path/0`
  anchor and is NOT registered in `Monitoring.Registry` (to avoid the 1-min tick
  auto-resolving alerts that the Oban job created). Resolution is handled manually
  by the Oban job via `Monitoring.resolve_alert_type/1`.

  ## Scope

  Platform-wide (single finding, scope_key: "meilisearch"). Cross-project alert
  — evaluated independently of any project's deploy cycle.

  ## Shadow graduation

  Ships in shadow until 2026-06-12, routes :notify thereafter.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Legacy rsync path; human."}

  @shadow_until ~U[2026-06-12 00:00:00Z]

  @impl true
  def runbook_path, do: "meilisearch.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: @shadow_until

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "Meilisearch sync lag: server2 data trails server1. Check the rsync cron on server1 " <>
      "(crontab -l | grep meilisearch), verify WireGuard connectivity to server2, " <>
      "check disk space on server2 (/var/lib/meilisearch/data/), and ensure the " <>
      "meilisearch container is running on server2. See runbook meilisearch.md."
  end

  @impl true
  def evaluate do
    # Out-of-band detection — see OpsCenter.Jobs.MeilisearchSyncCheck.
    # Always returns [] to avoid interfering with the Oban job's lifecycle.
    []
  end
end
