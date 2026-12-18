defmodule OpsCenter.Jobs.OrphanVmReaper do
  @moduledoc """
  Detects orphan VMs: replicas whose `observed_version` does not match
  `desired_version` AND whose version is not the `previous_version` of
  any open `SwapAttempt`.

  An orphan VM is a Firecracker process running an artifact hash that
  neither matches the current intent nor is part of an in-progress
  phased swap. These are the residual VMs from corrupted swap
  bookkeeping (B-050) — the old VM survived because `swap_reap_old`
  read a nil `previous_version` or the swap was prematurely abandoned.

  This job detects and alerts. It does NOT stop VMs — the reconciler
  will handle cleanup on the next swap cycle, or the operator can use
  the `/drift` per-row button (B-010) to stop an identified orphan.

  Runs every 10 minutes alongside the reconciler shadow run.

  ## It was dead for at least a week (fixed 2026-07-29)

  `detect_orphans/0` selected `rs.server_name`. `replica_states` has
  `server_id` — the name lives on `servers` — so every run raised
  Postgres 42703 (`errorMissingColumn`). With `max_attempts: 1` that is an
  immediate discard, and nothing on this fleet alerts on discarded Oban
  jobs: **993 runs, 993 discarded, zero successes** across the 7-day Oban
  retention window (almost certainly since B-012 dropped the column).

  A detector that raises is indistinguishable, from the outside, from a
  detector that keeps finding nothing — the same class as B-772 / B-775 /
  the `SliWindow` sink in `VmStartStep`. Two changes so it cannot recur
  quietly: the query is exercised by a test that runs it against the real
  schema (an invalid column fails the build, not production), and a query
  failure is now caught and logged at `error` with its own telemetry
  event instead of vanishing into a discarded job.

  This became load-bearing on 2026-07-29: B-445 §D10 moved the reap off
  the reconciler tick, so an `OpsCenter.Jobs.SwapReapWorker` that exhausts
  its retries leaves exactly the orphan this job is meant to surface.

  The `NOT EXISTS` is scoped per PLACEMENT as well as per server: with
  co-located placements (example_app web + ingest on one host) an open
  attempt for `default` would otherwise mask a genuine orphan on
  `ingest` — the same mis-scoping class as the B-512 reap mis-target.

  ## A rolling hold is not an orphan (B-1883)

  While one server swaps, the rolling gate holds every later-ordered server on
  the OLD version on purpose — with no swap attempt of its own. Those rows read
  `observed != desired` with no excusing attempt on their server, so on
  2026-10-10 this job logged other_app's serving a compute host VM as an
  orphan; it was recycled and the rollout deadlocked. A replica is therefore
  also excused while an open attempt exists for the same project + placement on
  ANOTHER server: the rollout is in flight and this server is waiting its turn.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Repo

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    case detect_orphans() do
      {:error, reason} ->
        Logger.error(
          "OrphanVmReaper: detection query FAILED — #{inspect(reason, limit: 5)}. " <>
            "No orphan detection ran this cycle; a leaked VM would go unreported."
        )

        :telemetry.execute([:ops_center, :reconciler, :orphan_detection_failed], %{count: 1}, %{})

        :ok

      [] ->
        Logger.debug("OrphanVmReaper: no orphan VMs found")

      orphans ->
        Enum.each(orphans, fn orphan ->
          Logger.warning(
            "OrphanVmReaper: orphan VM detected " <>
              "project=#{orphan.project_slug} server=#{orphan.server_name} " <>
              "placement=#{orphan.placement_name} " <>
              "observed=#{orphan.observed_version} desired=#{orphan.desired_version} " <>
              "health=#{orphan.health}"
          )
        end)

        Logger.warning(
          "OrphanVmReaper: found #{length(orphans)} orphan VM(s) — " <>
            "these VMs are running an artifact hash that matches neither " <>
            "the current intent nor an active swap's previous_version. " <>
            "They will be cleaned up on the next swap cycle or can be " <>
            "stopped via /drift per-row dispatch."
        )

        emit_telemetry(orphans)
    end

    :ok
  end

  @doc """
  Find replicas running a version that is neither the project's
  desired version nor the previous_version of an open SwapAttempt.

  Returns a list of maps with project/version/health details, or
  `{:error, reason}` if the query itself failed — a broken detector must
  announce itself rather than read as "nothing found".
  """
  def detect_orphans do
    case Repo.query(
           """
           SELECT
             rs.project_id::text,
             s.name AS server_name,
             rs.placement_name,
             rs.observed_version,
             rs.health,
             pi.desired_version,
             p.slug AS project_slug
           FROM replica_states rs
           JOIN project_intents pi ON pi.project_id = rs.project_id
           JOIN projects p ON p.id = rs.project_id
           JOIN servers s ON s.id = rs.server_id
           WHERE rs.observed_version IS NOT NULL
             AND rs.observed_version != pi.desired_version
             AND NOT EXISTS (
               SELECT 1 FROM swap_attempts sa
               WHERE sa.project_id = rs.project_id
                 AND sa.server_id = rs.server_id
                 AND coalesce(sa.placement_name, 'default')
                       = coalesce(rs.placement_name, 'default')
                 AND sa.ended_at IS NULL
                 AND sa.previous_version = rs.observed_version
             )
             AND NOT EXISTS (
               SELECT 1 FROM swap_attempts sa
               WHERE sa.project_id = rs.project_id
                 AND sa.server_id != rs.server_id
                 AND coalesce(sa.placement_name, 'default')
                       = coalesce(rs.placement_name, 'default')
                 AND sa.ended_at IS NULL
             )
           ORDER BY rs.inserted_at DESC
           LIMIT 50
           """,
           []
         ) do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [
                            project_id,
                            server_name,
                            placement_name,
                            observed_version,
                            health,
                            desired_version,
                            project_slug
                          ] ->
          %{
            project_id: project_id,
            project_slug: project_slug,
            server_name: server_name,
            placement_name: placement_name || "default",
            observed_version: observed_version,
            desired_version: desired_version,
            health: health
          }
        end)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp emit_telemetry(orphans) do
    :telemetry.execute(
      [:ops_center, :reconciler, :orphan_vm_detected],
      %{count: length(orphans)},
      %{
        orphans:
          Enum.map(orphans, fn o ->
            %{
              project: o.project_slug,
              server: o.server_name,
              placement: o.placement_name,
              observed: o.observed_version,
              desired: o.desired_version
            }
          end)
      }
    )
  end
end
