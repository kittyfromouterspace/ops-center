defmodule OpsCenter.Jobs.OrphanedQueueRowDetector do
  @moduledoc """
  Detects the invariant violation: a `build_queue` row is in a terminal
  state with an `artifact_hash` set, but no matching `BuildArtifact` row
  exists.

  Shape: `build_queue.status IN (:done, :failed)` AND
  `build_queue.artifact_hash IS NOT NULL` AND `build_artifacts` has no
  row for `(project_id, artifact_hash)`.

  This invariant was violated in the 2026-05-08 incident
  (build_agent/incident 2026-05-08-build-agent-silent-failures.md): a
  transient OpsCenter unreachability window dropped `register/1` calls but
  retried `mark_build_done` successfully, leaving a "done" queue row with
  no `BuildArtifact` row. `PromoteIntentOnReadyArtifact` never fired;
  deploys silently stopped.

  The root cause was fixed (B-019 retry-everywhere, commit `2163f15`), but
  the detector exists because the invariant can be violated by other
  causes (Postgres trigger errors, malformed POSTs, race in
  `PromoteIntentOnReadyArtifact`). We want to know when it happens,
  regardless of cause.

  Runs daily (00:30 UTC). Emits a `:notify`-tier alert per
  `docs/playbook/05-monitoring.md` so the operator sees it without paging.

  Recovery: see `infrastructure/runbooks/orphaned-build-queue-row.md`.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Repo

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    case detect_orphans() do
      [] ->
        Logger.debug("OrphanedQueueRowDetector: no orphaned rows found")

      orphans ->
        Enum.each(orphans, fn row ->
          Logger.warning(
            "OrphanedQueueRowDetector: build_queue row has no BuildArtifact " <>
              "id=#{row.id} project_id=#{row.project_id} artifact_hash=#{String.slice(row.artifact_hash || "", 0, 12)} status=#{row.status}"
          )
        end)

        Logger.warning(
          "OrphanedQueueRowDetector: found #{length(orphans)} orphaned queue row(s) — " <>
            "see infrastructure/runbooks/orphaned-build-queue-row.md for recovery"
        )

        maybe_emit_alert(orphans)
    end

    :ok
  end

  @doc """
  Find all terminal `build_queue` rows whose `artifact_hash` has no
  matching `BuildArtifact` row. Exposed for use in tests.
  """
  def detect_orphans do
    {:ok, %{rows: rows}} =
      Repo.query(
        """
        SELECT bq.id::text, bq.project_id::text, bq.artifact_hash, bq.status
        FROM build_queue bq
        WHERE bq.status IN ('done', 'failed')
          AND bq.artifact_hash IS NOT NULL
          AND NOT EXISTS (
            SELECT 1 FROM build_artifacts ba
            WHERE ba.project_id = bq.project_id
              AND ba.artifact_hash = bq.artifact_hash
          )
        ORDER BY bq.inserted_at DESC
        LIMIT 100
        """,
        []
      )

    Enum.map(rows, fn [id, project_id, artifact_hash, status] ->
      %{
        id: id,
        project_id: project_id,
        artifact_hash: artifact_hash,
        status: status
      }
    end)
  end

  defp maybe_emit_alert(orphans) do
    # Surface as a warning-level log event that the monitoring tier
    # can pick up (the alert rules scan structured logs). We don't
    # crash the job or fire pagers — this is a data-quality issue,
    # not an active outage. Operator can recover manually from the
    # runbook.
    Logger.warning(
      "invariant_violation=orphaned_build_queue_rows count=#{length(orphans)} " <>
        "ids=#{inspect(Enum.map(orphans, & &1.id))} " <>
        "runbook=infrastructure/runbooks/orphaned-build-queue-row.md"
    )
  end
end
