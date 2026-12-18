defmodule OpsCenter.Monitoring.Rules.ArtifactGcStalled do
  @moduledoc """
  B-112: **ArtifactGc has stopped deleting — artifacts pile up at
  `:gc_eligible`.**

  The 2026-06-07 disk-saturation incident ran for *weeks* because GC
  "completed" green every hour while deleting nothing (a scanner key bug
  perpetually refreshed `updated_at`, and the grace gate read that column).
  `gc_eligible` rows accumulated to 332 and the artifact stores grew to
  381/615 GB, taxing the Patroni leader's disk — and the only signal was
  store size, which nobody alerts on. "GC exists" silently stopped meaning
  "GC works."

  This rule is the canary: it fires when any artifact has been
  `:gc_eligible` longer than **2× the GC grace window** (the delete phase
  should have removed it on the very next hourly run after one grace
  window; 2× leaves headroom for a transient deferral — a peer briefly
  unreachable). A non-empty, sustained backlog past 2× grace means the
  delete path is wedged (the exact silent failure), not just slow.

  Grade is by how stale the oldest stuck row is and how many are stuck.
  Quiet by construction when GC is healthy: fresh `:gc_eligible` rows
  inside their grace window don't count (they're correctly waiting).

  Scope: fleet-level (`scope_key: "artifact_gc"`) — GC is a single Oban
  job, so one finding is the right granularity.

  Ships in `:shadow` until 2026-06-15; flip to active `:notify` after a
  clean week. Closes B-112's owed observability criterion.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :gap, action: nil, note: "Needs a diagnosis of the deferring peer RPC; no primitive."}

  # ArtifactGc's grace window (`@grace_window_seconds` = 24h). A row should
  # be deleted within one grace window + one hourly tick; 2× is the
  # "something is wrong, not just slow" threshold.
  @grace_window_seconds 24 * 3600
  @stalled_after_seconds 2 * @grace_window_seconds

  @impl true
  def runbook_path, do: "artifact-gc-stalled.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2026-06-15 00:00:00Z]

  @impl true
  def evaluate do
    case stuck_rows() do
      {:ok, 0, _oldest_age_s} ->
        []

      {:ok, count, oldest_age_s} ->
        findings(count, oldest_age_s)

      :error ->
        # A read failure is not evidence of a GC stall — stay quiet
        # (HeartbeatWatchdog / DB-health rules own DB-down signalling).
        []
    end
  end

  @doc """
  Pure finding builder — separated from the DB read so tests need no
  database. `count` artifacts stuck `:gc_eligible` past 2× grace, the
  oldest for `oldest_age_s` seconds.
  """
  def findings(count, _oldest_age_s) when count <= 0, do: []

  def findings(count, oldest_age_s) do
    oldest_days = Float.round(oldest_age_s / 86_400, 1)

    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: "artifact_gc",
        severity: :warning,
        message:
          "#{count} artifact(s) stuck :gc_eligible past 2× the GC grace window " <>
            "(oldest #{oldest_days}d) — ArtifactGc is not deleting (B-112 canary)",
        metadata: %{
          "stuck_count" => count,
          "oldest_age_days" => oldest_days,
          "stalled_after_hours" => div(@stalled_after_seconds, 3600),
          "recommended_action" =>
            "ArtifactGc's delete phase is not completing. Check the OpsCenter " <>
              "log for 'ArtifactGc deferring row' (peer unreachable → distribution/RPC " <>
              "down) or fusebox artifact-scanner churn re-touching rows. See runbook " <>
              "artifact-gc-stalled.md."
        }
      }
    ]
  end

  @impl true
  def remediation_hint do
    "ArtifactGc has stopped deleting :gc_eligible artifacts (disk grows unbounded). " <>
      "Check 'ArtifactGc deferring row' warnings (a peer's rm RPC failing) and that the " <>
      "fusebox inventory isn't re-touching rows. Runbook: artifact-gc-stalled.md."
  end

  # Count `:gc_eligible` artifacts whose grace clock (gc_eligible_at, or
  # inserted_at for legacy NULL rows) is older than 2× the grace window,
  # plus the oldest age in seconds. Raw SQL — same access pattern as the
  # ArtifactGc job itself.
  defp stuck_rows do
    sql = """
    SELECT count(*),
           coalesce(
             extract(epoch from (now() at time zone 'utc')
                     - min(coalesce(gc_eligible_at, inserted_at)))::bigint,
             0)
    FROM build_artifacts
    WHERE status = 'gc_eligible'
      AND coalesce(gc_eligible_at, inserted_at)
            < (now() at time zone 'utc') - make_interval(secs => $1)
    """

    case OpsCenter.Repo.query(sql, [@stalled_after_seconds]) do
      {:ok, %{rows: [[count, oldest_age_s]]}} ->
        {:ok, count || 0, oldest_age_s || 0}

      other ->
        Logger.warning("ArtifactGcStalled: stuck_rows query failed: #{inspect(other)}")
        :error
    end
  end
end
