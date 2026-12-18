defmodule OpsCenter.ControlPlane.BuildClaim do
  @moduledoc """
  Atomic, race-safe claim of the next available `BuildQueue` row.

  Multiple `BuildAgent.QueuePoller` instances (one per build VM) all
  poll the same OpsCenter `/api/internal/build-queue/claim` endpoint.
  Without atomic claim semantics, two pollers can read the same row
  and both `UPDATE :claim`, resulting in either:

    * Duplicate concurrent builds for the same `(project, source_ref)`.
    * Both builders thinking they own a row, then both POSTing
      `:done` / `:failed`.

  ## Re-offer: making the claim idempotent (B-926)

  A claim is a state transition whose acknowledgement can be lost. If
  the HTTP response to `/claim` never reaches the agent (transport
  timeout — routinely caused by an ops_center deploy swapping the very
  control plane the agent is talking to), the row is `:building`
  server-side but the agent believes it got nothing. Before B-926 that
  row was doubly unreachable: it is no longer `queued`, *and* it blocks
  its own project via the per-project `:building` guard below. The agent
  polled every 5 s and was told 204 forever; the queue stalled until
  `StaleBuildReaper`'s 90-minute age bound (observed live 2026-08-05:
  27 minutes of a blocked ops_center queue with a completely idle build
  agent).

  So before selecting a `queued` row we re-offer any row that is already
  `:building` and `claimed_by` *this* worker. A lost ack now costs one
  poll interval instead of 90 minutes, and `claim` satisfies the
  manifest §2.2 "the queue endpoints are idempotent" / §4 invariant 2 /
  playbook R6 promise that the other two queue endpoints already keep.

  **Why an unconditional re-offer cannot hand a worker a build it is
  actually running:** `BuildAgent.QueuePoller` has a single in-flight
  slot and does not claim while it is occupied — `handle_info(:tick,
  %{in_flight: pid})` (build_agent `lib/build_agent/queue_poller.ex`)
  reschedules the tick and returns *without* calling `claim_next_build`
  whenever the build task is alive. A poll is therefore an assertion of
  idleness, and an idle agent that owns a `:building` row is itself the
  evidence that its claim ack was lost. `build_agent`'s
  `queue_poller_idle_only_test.exs` locks that property; if the poller
  ever gains a second slot or polls mid-build, this re-offer must become
  conditional (the agent would have to send its current build id) —
  that test is the tripwire.

  The re-offer is a pure read: it takes a row lock and returns the row,
  writing nothing. In particular it does **not** refresh `claimed_at`,
  so `StaleBuildReaper` still bounds the row from its *original* claim
  and remains a hard floor that repeated re-offers cannot push out.

  This module enforces two SQL statements inside a transaction:

    1. **Skip-locked FIFO with newest-wins per project** — among all
       eligible projects, the one whose most recent queued row has the
       oldest `inserted_at` is selected (cross-project fairness). Within
       that project, the NEWEST `:queued` row is claimed. A second
       concurrent caller transparently moves to the next project via
       `FOR UPDATE SKIP LOCKED`.
    2. **Per-project serialization** — a row is only eligible if its
       project has *no other row currently `:building`*. This is the
       "at most one `:building` row per project at a time" invariant
       from `docs/future-architecture.md` §4.4.
    3. **Supersede** — any older `:queued` rows for the same project are
       immediately cancelled with `error_message: "superseded by <sha>"`.
       This prevents the queue from draining stale intermediate commits
       when a project receives multiple rapid pushes. The claimed row is
       always HEAD at the time of the claim.

  Returns:

    * `{:ok, %BuildQueue{}}` — the row that was just claimed, fully
      loaded by Ash so the controller can build its response.
    * `{:ok, :none}` — nothing eligible right now. The caller should
      tell the worker `204 No Content` and let it back off.
    * `{:error, term}` — DB error, surfaced for logging.
  """

  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Repo

  require Logger

  @doc """
  Claim the newest queued build for the oldest-waiting eligible project,
  cancelling any intermediate queued rows for that project.

  `worker_node` is the build agent's BEAM node name (e.g.
  `"build_agent@172.20.1.11"`). It's stored on the row so we can
  attribute work to a specific builder later.
  """
  @spec claim_next(String.t()) :: {:ok, struct() | :none} | {:error, term()}
  def claim_next(worker_node) when is_binary(worker_node) do
    # Statement 0 (B-926): re-offer a row this worker already owns.
    #
    # Pure read — `FOR UPDATE ... SKIP LOCKED` so two callers can never be
    # handed the same row inside overlapping transactions, but nothing is
    # written: `claimed_at` in particular is left at the ORIGINAL claim time
    # so the StaleBuildReaper age bound cannot be pushed out by re-offers.
    #
    # `claimed_at ASC` is only a tiebreak; in practice a single-slot agent can
    # strand at most one row. Ordering makes the choice deterministic if two
    # ever accumulate, and drains them oldest-first.
    reoffer_sql = """
    SELECT bq.id, bq.project_id, bq.source_ref
    FROM build_queue bq
    WHERE bq.status = 'building'
      AND bq.claimed_by = $1
    ORDER BY bq.claimed_at ASC
    FOR UPDATE SKIP LOCKED
    LIMIT 1;
    """

    # Statement 1: claim the newest queued row for the oldest-waiting eligible project.
    #
    # The extra NOT EXISTS ensures we only consider a row if there is no NEWER
    # queued row for the same project — this selects the HEAD commit. The
    # (inserted_at, id) tuple in the comparison breaks ties deterministically.
    # ORDER BY inserted_at ASC then picks the project that has been waiting
    # longest (cross-project FIFO, measured by when HEAD was pushed).
    claim_sql = """
    UPDATE build_queue bq
    SET status     = 'building',
        claimed_by = $1,
        claimed_at = now() at time zone 'utc',
        updated_at = now() at time zone 'utc'
    WHERE bq.id = (
      SELECT inner_bq.id
      FROM build_queue inner_bq
      WHERE inner_bq.status = 'queued'
        AND NOT EXISTS (
          SELECT 1 FROM build_queue blocking
          WHERE blocking.project_id = inner_bq.project_id
            AND blocking.status = 'building'
        )
        AND NOT EXISTS (
          SELECT 1 FROM build_queue newer
          WHERE newer.project_id = inner_bq.project_id
            AND newer.status = 'queued'
            AND (newer.inserted_at, newer.id) > (inner_bq.inserted_at, inner_bq.id)
        )
      ORDER BY inner_bq.inserted_at ASC
      FOR UPDATE OF inner_bq SKIP LOCKED
      LIMIT 1
    )
    RETURNING bq.id, bq.project_id, bq.source_ref;
    """

    # Statement 2: cancel any older queued rows for the same project.
    # Safe to run without an extra lock because the `:building` row set in
    # statement 1 prevents any concurrent claimer from touching this project.
    # Parameters: $1=source_ref, $2=claimed_id (UUID), $3=project_id (UUID).
    supersede_sql = """
    UPDATE build_queue
    SET status        = 'cancelled',
        error_message = 'superseded by ' || $1 || ' (' || left($2::text, 8) || ')',
        finished_at   = now() at time zone 'utc',
        updated_at    = now() at time zone 'utc'
    WHERE project_id = $3
      AND status = 'queued'
      AND id != $2
    RETURNING id;
    """

    fn ->
      case reoffer(reoffer_sql, worker_node) do
        {:ok, :none} -> fresh_claim(claim_sql, supersede_sql, worker_node)
        {:ok, %BuildQueue{} = row} -> row
        {:error, reason} -> rollback(reason)
      end
    end
    |> Repo.transaction()
    |> case do
      {:ok, :none} -> {:ok, :none}
      {:ok, %BuildQueue{} = row} -> {:ok, row}
      {:error, _} = err -> err
    end
  end

  # B-926. Runs inside the caller's transaction.
  defp reoffer(reoffer_sql, worker_node) do
    with {:ok, result} <- Repo.query(reoffer_sql, [worker_node]),
         {:ok, id, project_id, source_ref} <- parse_claim(result),
         {:ok, row} <- Ash.get(BuildQueue, id, authorize?: false) do
      Logger.warning(
        "BuildClaim: RE-OFFERING id=#{uuid_str(id)} project_id=#{uuid_str(project_id)} " <>
          "source_ref=#{String.slice(source_ref || "", 0, 12)} worker=#{worker_node} " <>
          "— worker asked for work while already owning this :building row, " <>
          "so its original claim ack was lost (B-926)"
      )

      {:ok, row}
    else
      {:ok, :none} -> {:ok, :none}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fresh_claim(claim_sql, supersede_sql, worker_node) do
    with {:ok, claim_result} <- Repo.query(claim_sql, [worker_node]),
         {:ok, claimed_id, project_id, source_ref} <- parse_claim(claim_result),
         {:ok, sup_result} <-
           Repo.query(supersede_sql, [source_ref, claimed_id, project_id]) do
      superseded_count = length(sup_result.rows)

      case Ash.get(BuildQueue, claimed_id, authorize?: false) do
        {:ok, row} ->
          Logger.info(
            "BuildClaim: claimed id=#{uuid_str(claimed_id)} project_id=#{uuid_str(project_id)} " <>
              "source_ref=#{String.slice(source_ref || "", 0, 12)} " <>
              "worker=#{worker_node} superseded=#{superseded_count}"
          )

          row

        {:error, reason} ->
          rollback(reason)
      end
    else
      {:ok, :none} ->
        :none

      {:error, reason} ->
        rollback(reason)
    end
  end

  defp rollback(reason) do
    Logger.warning("BuildClaim: SQL failed reason=#{inspect(reason)}")
    Repo.rollback(reason)
  end

  defp parse_claim(%{rows: []}), do: {:ok, :none}

  defp parse_claim(%{rows: [[id, project_id, source_ref]]}) do
    {:ok, id, project_id, source_ref}
  end

  # Postgrex hands back `uuid` columns from a raw `Repo.query` as 16-byte
  # BINARIES, not the hyphenated text form. Interpolating one into a log
  # message produces invalid UTF-8, and OTP's logger then drops the whole
  # line with `FORMATTER ERROR: bad return value` — so "BuildClaim: claimed
  # id=…", the one durable record of a claim, was unprintable. Found while
  # adding the B-926 re-offer log; the pre-existing claim log had the same
  # latent defect and had simply never been read closely.
  #
  # Only the LOG messages are normalised: the raw binaries are re-bound as
  # `uuid` query parameters in `supersede_sql`, where Postgrex requires the
  # 16-byte form and rejects the text form outright.
  #
  # `Ecto.UUID.cast/1` normalises both representations, so this is safe if
  # the driver's shape ever changes.
  defp uuid_str(value) do
    case Ecto.UUID.cast(value) do
      {:ok, text} -> text
      :error -> inspect(value)
    end
  end
end
