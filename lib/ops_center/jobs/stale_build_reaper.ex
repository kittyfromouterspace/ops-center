defmodule OpsCenter.Jobs.StaleBuildReaper do
  @moduledoc """
  Fails any `BuildQueue` row stuck in `:building` longer than the
  longest expected build. Runs every minute via Oban Cron.

  Per the manifest §4 invariant "at most one `:building` row per
  project" and §5.1 #4: a zombie row blocks the FIFO claim path for
  that project (`OpsCenter.ControlPlane.BuildClaim` skips any row
  whose project has another `:building` row in flight). Build agents
  retry on transport errors, but a builder that crashed mid-build —
  or got killed before POSTing `/api/internal/build-queue/:id/done`
  or `…/failed` — never updates the row. The queue silently stalls
  for that project. This worker is the self-healing tail.

  Threshold: `claimed_at` older than `@stale_after_seconds`. Set well
  beyond the slowest known build. A plain prod release on the build VM
  is ≈ 8–10 minutes, but a COLD from-source Rustler NIF build
  (example_app's `exampleapp_delta_nif` delta-rs stack: rustup install +
  ~13 min cold cargo compile of the arrow/datafusion/delta-rs tree +
  release assembly) legitimately runs ~30 minutes on a fresh VM / cold
  cargo cache — so the threshold sits above that, with margin for
  transient build-VM hiccups.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Repo

  require Logger

  # B-095: raised from 900→1800s. Heavy builds (example_app, ops_center) legitimately
  # approach 900s even when healthy — the old threshold was causing false reapers that
  # blocked the pipeline.
  #
  # B-705 follow-up: raised 1800→3600s. example_app had started baking a from-source
  # Rustler NIF (delta-rs) and a cold build ran ~30 min, so the 1800s reaper was
  # flagging completed builds "failed" at age≈1801s.
  #
  # B-716 (2026-07-26): lowered 3600→2700s. The reason those builds were ~30 min is
  # now fixed — `mix clean` was deleting Rustler's cargo target dir (it lives inside
  # the app's build dir, which `mix clean` rm -rf's), and `mix deps.clean --unused`
  # was deleting every OTHER project's `_build` across the then-shared parent.
  # Measured on the same project and build host after both fixes:
  #
  #   warm cache   3m36s  (216s)   ← the normal case now: 374/374 cargo rlibs reused
  #   cold cache  30m38s  (1838s)  ← only after a cache loss
  #
  # B-716 again, hours later: raised 2700→5400s. The 2700 was derived from ONE
  # project's cold rebuild (example_app, 1838s) and applied to all of them. It then
  # reaped a HEALTHY other_app build at age=2713s while it was still
  # compiling deps — rebar3 running, cache climbing 11→46 dirs. A second fourth_app build
  # re-queued immediately and would have been reaped identically: a loop in which
  # that project could never deploy again.
  #
  # What the retained history (2434 rows, ~3 months) says about SUCCESSFUL builds,
  # claimed → finished:
  #
  #   project                  n     p95      max
  #   example_app             1402   7285s    7411s
  #   ops_center             572   1585s    7347s
  #   fusebox                202   7211s    7265s
  #   other_app        17    608s     644s
  #   blog                    21    462s     500s
  #   third_app          17    381s     385s
  #   build_agent             34    198s     322s
  #   coding_agent             45    199s     244s
  #
  # Two things that table hides, and both bit here:
  #   1. The large p95s ARE the B-716/B-717 bug (every build rebuilt the cargo
  #      target dir and wiped every other project's `_build`). Post-fix, warm
  #      builds are minutes — example_app 182s, ops_center 139s, measured today.
  #      So the historical table understates how fast warm builds now are, and
  #      says nothing about how slow a COLD one is.
  #   2. All 17 other_app rows are WARM builds. fourth_app had never built cold,
  #      so its 644s max carries no information about a cold compile of its dep
  #      tree (ex_cldr and friends). That is precisely the case 2700s killed.
  #
  # 5400s covers a cold build of the heaviest dep tree with margin while still
  # bounding a true zombie to 90 min.
  #
  # This is a stopgap, and the shape is wrong: age is a bad proxy for "zombie".
  # A build still emitting output and growing its cache is alive at ANY age,
  # and a build whose worker died is dead at one minute. The durable fix is
  # liveness-based (last progress / claiming-node alive), not age-based — see
  # B-122 for the adjacent build_agent-heartbeat work. Until then, every change
  # to this number must be checked against MORE THAN ONE project, warm and cold.
  @stale_after_seconds 90 * 60

  @doc """
  How long a claimed `:building` row may live before this reaper calls it dead.

  This is the fleet's definition of "a build is still running". B-1209: the
  reconciler's quiesce guard used to have its own, much shorter answer (no row
  write for 300 s), and that disagreement let a build_agent swap kill a live
  compile. Anything asking "is a build in flight?" uses this number.
  """
  @spec stale_after_seconds() :: pos_integer()
  def stale_after_seconds, do: @stale_after_seconds

  # B-731: the ORPHAN path — a liveness check, not an age check.
  #
  # `claimed_by` is the claiming builder's node name, `build_agent_<12hex>@<ip>`,
  # where the hex is the artifact hash of the VM that claimed the row. If that VM
  # no longer exists, the build died with it and no amount of waiting will finish
  # it. Today such a row waits out the full age bound before anyone notices; the
  # queue history even carries a hand-written `"orphaned: claiming node
  # (4be271a@.35) reaped during B-137 recovery swap"`, i.e. someone already had to
  # reason about exactly this by hand.
  #
  # This is the "safe AND quick" split the age bound cannot express on its own:
  #   - claimer gone      -> reap after a short grace, ~9x faster than the age bound
  #   - claimer alive     -> only the long age bound applies, so a slow-but-live
  #                          build (a cold dep tree) is never cut short
  #
  # Fails SAFE in every ambiguous case: unparseable `claimed_by`, no live replicas
  # at all (that reads as a monitoring outage, not a dead builder), or any query
  # error -> fall through to the age bound alone.
  @orphan_grace_seconds 10 * 60
  # A replica whose heartbeat is older than this is not counted as live. Generous
  # on purpose — a brief heartbeat gap must never be read as "the builder is gone".
  @live_heartbeat_seconds 5 * 60

  @impl Oban.Worker
  def perform(_job) do
    # Pick candidate ids in SQL (avoids Ash/DateTime comparison quirks
    # against `:utc_datetime_usec` columns) then load + transition each
    # via Ash to keep the audit trail / after_action hooks consistent.
    {:ok, %{rows: rows}} =
      Repo.query(
        """
        SELECT id::text, claimed_by, claimed_at,
               extract(epoch from ((now() at time zone 'utc') - claimed_at))::int AS age_s
        FROM build_queue
        WHERE status = 'building'
          AND claimed_at < (now() at time zone 'utc') - make_interval(secs => $1)
        """,
        [min(@orphan_grace_seconds, @stale_after_seconds)]
      )

    live = live_builder_hashes()

    rows
    |> Enum.map(fn [id, claimed_by, claimed_at, age_s] ->
      {id, reap_reason(claimed_by, claimed_at, age_s, live)}
    end)
    |> Enum.reject(fn {_id, reason} -> is_nil(reason) end)
    |> Enum.each(fn {id, reason} -> reap(id, reason) end)

    :ok
  end

  # Which rule fired, or nil to keep the row. Named rather than boolean so the
  # error_message says why — "stale :building > 5400s (age=700s)" is
  # self-contradictory and was the recorded reason on every orphan reap.
  defp reap_reason(claimed_by, claimed_at, age_s, live) do
    cond do
      age_s >= @stale_after_seconds ->
        "age bound: :building for #{age_s}s (> #{@stale_after_seconds}s)"

      age_s < @orphan_grace_seconds ->
        nil

      claimer_restarted_since_claim?(claimed_by, claimed_at) ->
        "orphaned (B-781): builder #{claimed_by} RESTARTED after claiming at #{claimed_at} " <>
          "— a claim cannot outlive the process that made it (age=#{age_s}s)"

      claimer_absent?(claimed_by, live) ->
        "orphaned: claiming builder #{claimed_by} is not among live replicas (age=#{age_s}s)"

      true ->
        nil
    end
  end

  # The original check: is the claiming ARTIFACT still among live replicas?
  defp claimer_absent?(claimed_by, live) do
    live != [] and
      case claiming_hash(claimed_by) do
        nil -> false
        hash -> hash not in live
      end
  end

  # B-781: the check the hash comparison structurally cannot make.
  #
  # `claimed_by` is `build_agent_<12hex>@<ip>`. When the builder VM is recreated
  # at the SAME artifact and the pool returns the SAME IP, the new node's name is
  # byte-identical to the dead claimer's — so `claimer_absent?/2` sees it as
  # alive and the row waits out the full 90-minute bound. That is exactly what
  # happened on 2026-07-29: a build claimed at 07:12:28 was killed when fusebox
  # recreated the builder at ~07:19 (B-726), and the queue stayed blocked for
  # 63+ minutes with the builder idle at load 0.00.
  #
  # A claim cannot outlive the process that made it. `vm_start_steps` (B-445 §A)
  # records every VM start with its `vm_name` and `occurred_at`, so a start-span
  # for the claiming artifact that is NEWER than `claimed_at` proves the builder
  # restarted after claiming — regardless of whether its name changed.
  #
  # Fails SAFE: no matching rows, an unparseable claimed_by, or any query error
  # all yield false, leaving the age bound as the only backstop (today's
  # behaviour).
  defp claimer_restarted_since_claim?(claimed_by, claimed_at) do
    with hash when is_binary(hash) <- claiming_hash(claimed_by),
         {:ok, %{rows: [[count]]}} <-
           Repo.query(
             """
             SELECT count(*)
             FROM vm_start_steps
             WHERE vm_name LIKE '%' || $1 || '%'
               AND occurred_at > $2
             """,
             [hash, claimed_at]
           ) do
      count > 0
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp claiming_hash(claimed_by) when is_binary(claimed_by) do
    case Regex.run(~r/_([0-9a-f]{12})@/, claimed_by) do
      [_, hash] -> hash
      _ -> nil
    end
  end

  defp claiming_hash(_), do: nil

  # 12-hex prefixes of every replica reporting a fresh heartbeat. An empty list
  # disables the orphan path entirely (see the fail-safe note above).
  defp live_builder_hashes do
    case Repo.query(
           """
           SELECT DISTINCT left(observed_version, 12)
           FROM replica_states
           WHERE observed_version IS NOT NULL
             AND last_heartbeat_at > (now() at time zone 'utc') - make_interval(secs => $1)
           """,
           [@live_heartbeat_seconds]
         ) do
      {:ok, %{rows: rows}} -> Enum.map(rows, fn [h] -> h end)
      _ -> []
    end
  rescue
    _ -> []
  end

  defp reap(id, reason) when is_binary(id) do
    case Ash.get(BuildQueue, id, authorize?: false) do
      {:ok, row} ->
        reap(row, reason)

      {:error, err} ->
        Logger.error("StaleBuildReaper get failed id=#{id} reason=#{inspect(err)}")
    end
  end

  defp reap(%BuildQueue{} = row, reason) do
    age_s = DateTime.diff(DateTime.utc_now(), row.claimed_at, :second)

    msg = "reaped: #{reason}"

    Logger.warning(
      "StaleBuildReaper failing row id=#{row.id} project_id=#{row.project_id} source_ref=#{String.slice(row.source_ref || "", 0, 12)} age_s=#{age_s}"
    )

    row
    |> Ash.Changeset.for_update(:mark_failed, %{error_message: msg}, authorize?: false)
    |> Ash.update(authorize?: false)
    |> case do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.error("StaleBuildReaper mark_failed failed id=#{row.id} reason=#{inspect(reason)}")
    end
  end
end
