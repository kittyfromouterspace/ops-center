defmodule OpsCenter.Planning.NumberAllocator do
  @moduledoc """
  Allocates the next `B-NNN` backlog number (B-802).

  ## Why this module exists

  This logic was written twice — `OpsCenter.Domain.AgentFindingFile.next_number/0`
  and `OpsCenter.Domain.OptimizationMissionFile.next_number/0` were byte-for-byte
  identical — while the one human/agent-facing filing path, `create_backlog_item`,
  had none and made the caller supply a number instead.

  That was not a small ask. The documented way to guess it
  (`tools/ops-planning/SKILL.md`: "fetch the current max via `list_backlog` +
  `backlog_history`") could not work: `list_backlog` sorts by leverage
  (`impact desc, complexity asc, number asc`), so the highest numbers sort LAST
  and the invisible 25-row cap truncates before reaching them. Measured against
  prod on 2026-07-29 with 370 active tickets: the highest number visible via
  `list_backlog` was B-785 and via `backlog_history` B-797, against a real max of
  B-799. Agents following the instructions correctly proposed a taken number.

  ## Concurrency (B-849 — this replaced a transaction-scoped advisory lock)

  The number comes from a Postgres sequence, `backlog_item_number_seq`.
  `nextval` is atomic, never waits, and is not rolled back — concurrent
  allocators cannot be handed the same value, and none of them blocks another.

  The original implementation read `max(number) + 1` under
  `pg_advisory_xact_lock`. That was correct but structurally fragile: a
  `max()`-based read is only safe while the reader still holds exclusion, so the
  lock had to be transaction-scoped, which meant it was held for the *whole
  create* — every after-action hook, every `Oban.insert`, every commit-time
  wait. On 2026-07-30 one create stalled mid-transaction while the control plane
  was swapping and queued 22 others behind it for 28 minutes.

  `idle_in_transaction_session_timeout` (5 min, set cluster-wide since B-108) is
  not a defence here and was in effect throughout that incident. It bounds each
  *individual* holder, but the queue drains one victim per timeout window, and a
  session *waiting* on a lock is `active`, which the timeout does not apply to at
  all. N waiters therefore cost N × 5 min. Removing the lock is the fix; making
  the timeout tighter only makes the same wedge shorter.

  ## Numbers move forward, never back

  A sequence also closes a footgun the `max()` read had: deleting the highest
  ticket lowered the maximum, so the next allocation **reissued** a number that
  was already recorded in commit messages and other tickets. That happened on
  2026-07-30 (B-849 itself inherited a freed number). `nextval` never goes
  backwards, so a `B-NNN` is now retired permanently once handed out.

  Historical gaps are still not filled, for the same reason as before: reusing a
  gap would make two pieces of work share an identifier in everyone's notes.
  """

  alias OpsCenter.Repo

  require Logger

  @sequence "backlog_item_number_seq"

  # A drawn number can collide only with a row inserted OUTSIDE the sequence (an
  # import, a hand-written INSERT, a restore). Skipping past a contiguous block
  # of those is fine; a runaway means the sequence is seeded far below reality
  # and should be fixed by `ensure_floor/1`, not walked over silently.
  @max_skips 1_000

  @doc """
  The next free number, as `"B-NNN"`.

  Draws from `backlog_item_number_seq`, skipping any value already taken by an
  existing row. Takes no lock and blocks no other caller.
  """
  @spec next_number() :: String.t()
  def next_number, do: "B-#{draw(@max_skips)}"

  @doc """
  Raise the sequence so it can never hand out `number` or anything below it.

  Called when a caller supplies a number explicitly — importing, backfilling and
  filing a deliberately-chosen number are all real. Without this the sequence
  would keep handing out values below a manually-filed ticket and every draw
  would be a wasted skip.

  Non-transactional like `nextval`, so it holds even if the surrounding create
  rolls back. That direction is the safe one: the floor only ever rises, and the
  cost of it rising too far is a gap in the numbering, not a collision.
  """
  @spec ensure_floor(String.t() | nil) :: :ok
  def ensure_floor("B-" <> digits) do
    case Integer.parse(digits) do
      {n, ""} when n > 0 ->
        Repo.query!(
          "SELECT setval('#{@sequence}', GREATEST(last_value, $1::bigint), true) FROM #{@sequence}",
          [n]
        )

        :ok

      _not_a_plain_number ->
        :ok
    end
  end

  def ensure_floor(_), do: :ok

  defp draw(0) do
    raise "NumberAllocator: #{@max_skips} consecutive drawn numbers are already taken — " <>
            "#{@sequence} is seeded below the live maximum; reseed it before filing again"
  end

  defp draw(remaining) do
    %{rows: [[n]]} = Repo.query!("SELECT nextval('#{@sequence}')")

    if taken?(n) do
      Logger.info("NumberAllocator: B-#{n} already exists (filed outside the sequence) — skipping")

      draw(remaining - 1)
    else
      n
    end
  end

  defp taken?(n) do
    %{rows: [[taken]]} =
      Repo.query!("SELECT EXISTS (SELECT 1 FROM backlog_items WHERE number = $1)", ["B-#{n}"])

    taken
  end
end
