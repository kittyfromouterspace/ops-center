defmodule OpsCenter.Jobs.PruneExpiredBootTokens do
  @moduledoc """
  Daily retention prune of `vm_boot_tokens` (B-105).

  `BootTokenRefresher` (B-069, Oban `*/1`) keeps an unconsumed boot token
  alive for any present-but-unbootstrapped VM, rotating/minting on a short
  TTL (300s) so a leaked token dies fast. VMs that are up and healthy but
  never (re-)consume — bootstrapped long ago, or fed secrets via env file —
  accrue a dead row every cycle. By 2026-06-07 the table held **47k**
  expired-unconsumed + 4k consumed-expired rows (~33 days of churn) with no
  retention.

  This sweep deletes terminal tokens past their retention window:

    * **never consumed** and `expires_at < now - 1d` — expired and unconsumable.
      The original B-105 value pruned these on the SAME 7-day window as consumed
      ones, which let them pile up for a week while the refresher minted
      thousands more — on 2026-06-11, 14,444 of 14,481 rows were expired but only
      713 were >7d old (B-155). A 1-day grace is already far longer than any
      in-flight bootstrap could need.
    * **consumed** `> 7d` ago **and its VM is gone** — kept a week for forensics
      ("when did this VM last consume a token").

  ## A consumed token is the VM's re-boot credential, not a receipt (B-1549)

  `Secrets.consume_token/2` re-serves a consumed row on every later fetch,
  regardless of TTL, and `VmBootToken.delivery_tokens_for_replica` is exactly
  that row: the in-VM `OpsCenter.Runtime.Secrets.bootstrap!/0` re-reads
  `/run/ops/boot-token` on **every** BEAM start. Delete it and the VM runs fine
  until its next restart, then 401s (`invalid_token` = row not found) inside
  `runtime.exs` forever — `heart` re-execs the same dead token, and
  `BootTokenRefresher` only rotates *unconsumed* rows, so nothing re-mints it.

  The original predicate was `expires_at < now - 1d OR consumed_at < now - 7d`.
  Because the TTL is 300s, EVERY consumed token also matches the first clause a
  day after issue, so the 7-day consumed window never applied and the delivery
  row of every VM older than a day was deleted. 2026-09-14: the 04:50 run left
  8 rows; that morning's routine in-VM OOM kills put example_app ingest, build
  and compute into a permanent 401 heart loop (the build VM had OOM'd at 03:49,
  before the prune, and recovered). 13 more live VMs were one restart from the
  same fate.

  So the expiry clause is scoped to never-consumed rows, and a consumed row is
  never pruned while a replica with its `(server_name, vm_name)` still exists in
  `replica_states`. Matching on the replica row, not on a fresh heartbeat, is
  deliberate: a Fusebox pump gap at 04:50 must not read as "VM gone". A few old
  incarnations of the same `vm_name` may linger; that is bounded by recreates
  and far cheaper than deleting the live one.

  Batched (each batch its own bounded transaction) so a large backlog can't hold
  a long transaction or starve the leader. Deleting rows does not shrink the
  file — a one-off `VACUUM`/repack reclaims it if needed (same caveat as B-107;
  see host-services.md).

  Runs 04:50 UTC via Oban Cron, after the other retention jobs.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Repo

  require Logger

  # B-155: expired never-consumed tokens are unconsumable (300s TTL) → short
  # grace; consumed tokens of VMs that no longer exist keep a 7-day forensic window.
  @expired_grace_days 1
  @consumed_retention_days 7
  @batch_size 50_000
  # First run clears a large backlog; cap generously.
  @max_batches 100

  @impl Oban.Worker
  def perform(_job) do
    pruned = prune_batched()

    if pruned > 0 do
      Logger.info(
        "PruneExpiredBootTokens: pruned #{pruned} terminal boot tokens " <>
          "(never-consumed and expired >#{@expired_grace_days}d, or consumed " <>
          ">#{@consumed_retention_days}d by a VM that no longer exists)"
      )
    end

    :ok
  end

  defp prune_batched do
    Enum.reduce_while(1..@max_batches, 0, fn _i, total ->
      {:ok, %{num_rows: count}} =
        Repo.query(
          """
          DELETE FROM vm_boot_tokens
          WHERE id IN (
            SELECT t.id FROM vm_boot_tokens t
            WHERE (t.consumed_at IS NULL
                   AND t.expires_at < (now() AT TIME ZONE 'utc') - make_interval(days => $1))
               OR (t.consumed_at < (now() AT TIME ZONE 'utc') - make_interval(days => $2)
                   AND NOT EXISTS (
                     SELECT 1 FROM replica_states r
                     JOIN servers s ON s.id = r.server_id
                     WHERE s.name = t.server_name AND r.vm_name = t.vm_name
                   ))
            LIMIT $3
          )
          """,
          [@expired_grace_days, @consumed_retention_days, @batch_size],
          timeout: 60_000
        )

      if count < @batch_size do
        {:halt, total + count}
      else
        {:cont, total + count}
      end
    end)
  end
end
