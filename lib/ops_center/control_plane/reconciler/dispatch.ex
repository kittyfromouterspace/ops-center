defmodule OpsCenter.ControlPlane.Reconciler.Dispatch do
  @moduledoc """
  B-1462 steps 1–2: ONE actuator-dispatch boundary for the reconciler —
  the reactive Loop, the fallback worker (ReconcilerShadowRun), manual
  operations and repair jobs all dispatch through here.

  What this boundary guarantees today (extracted verbatim from
  `Reconciler.Loop.invoke_actuator/2`, which had been the only safe
  dispatch path — the fallback previously called `SwapBook.invoke_one/3`
  directly with NO fence and a hardcoded "default" placement):

  * **Placement-scoped fence** — a row lease in `actuation_leases` keyed
    `project:server:placement` (B-410: per-placement, so co-located
    placements actuate independently and cannot starve each other).
    BOTH runners contend on the same key, so a reactive dispatch and a
    fallback dispatch of one placement serialize. B-5299: acquire and
    release are single committed statements and the actuator runs with
    no transaction open; the lease used to be a `pg_try_advisory_xact_lock`
    whose 180 s transaction wrapped 300 s RPCs.
  * **Durable attempt before the fence** — `SwapBook.ensure_attempt_open/2`
    runs BEFORE the lease is taken, so the audit row does not share fate
    with a dispatch that dies mid-actuation (B-111).
  * **Catch-everything dispatch** — a `raise`/`exit`/`throw` mid-actuation
    (an :rpc brutal-kill, a DBConnection ownership exit) is recorded as a
    failed outcome instead of killing the runner (B-104 fix 2), and so is a
    lease the database cannot give (B-5299).

  Not here yet (ticket step 1.5): refusing `record_outcome` when the
  attempt generation rotated while the actuator ran.
  """

  alias OpsCenter.ControlPlane.Reconciler.Actuator
  alias OpsCenter.ControlPlane.Reconciler.Loop
  alias OpsCenter.ControlPlane.Reconciler.SwapBook
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Repo

  require Ash.Query
  require Logger

  # B-5299: how long an actuation lease lasts if its holder never releases it
  # (the node died mid-RPC). It must outlast the longest actuation: apply_config
  # and apply_version are 300 s RPCs, preceded by a boot-token push and artifact
  # checks. A live holder always releases on its own; this only bounds how long a
  # crashed one fences its placement.
  @lease_ttl_s 600

  @doc """
  Dispatch `action` for `ctx` (the shared actuator context — same shape
  `Reconciler.Loop.build_actuator_ctx/2` and the fallback build).

  Returns `{:ok, outcome, error_msg}` (`outcome` in `[:ok, :failed]`),
  or `{:not_attempted, reason}` when the placement fence was held.
  """
  def dispatch(action, ctx, opts \\ []) do
    via = Keyword.get(opts, :via, "dispatch")

    if action == :apply_config and not apply_retry?(ctx) and apply_in_flight?(ctx) do
      # B-2023: this placement was applied moments ago and its app has not yet
      # heartbeated back (Loop.apply_unconfirmed?/2 — the B-1615 predicate). A
      # second dispatch now would restart a replica that is still booting: the
      # other ops_center node's loop evaluated the same pair after the first
      # dispatch released the fence (2026-10-13 15:22, third_app
      # a compute host applied at 15:22:38 and again at 15:23:10).
      Logger.info(
        "Reconciler.Dispatch[#{via}]: apply_config already in flight project=#{ctx.project.slug} server=#{ctx.server.name} placement=#{placement(ctx)} — skipping duplicate"
      )

      {:not_attempted, :apply_in_flight}
    else
      do_dispatch(action, ctx, via)
    end
  end

  defp do_dispatch(action, ctx, via) do
    actuator = Actuator.configured()

    # B-410/B-397: key the actuation lock per PLACEMENT, not per (project,server).
    # Co-located placements (example_app web `default` + `ingest` on a compute host) actuate
    # independently — the shared per-server key let the constantly-swapping web
    # placement starve `ingest`'s swap dispatch (`:lock_not_acquired`). Placement
    # name is part of the vm_name/env/IP identity already, so per-placement locking
    # is race-safe. "default" for un-composed projects → byte-identical key.
    lock_key = lock_key(ctx)

    # B-111: open the SwapAttempt row BEFORE the dispatch — and OUTSIDE
    # the advisory-lock transaction below, so the row does not share
    # fate with a dispatch that dies mid-transaction (the
    # `dispatch_died` branch rolls the txn back). A failed-but-actually-
    # started `swap_start_new` then re-enters the phased machinery on
    # the next tick instead of converging straight past the health /
    # haproxy / drain gates with zero audit trail. See
    # SwapBook.ensure_attempt_open/2.
    SwapBook.ensure_attempt_open(action, ctx)

    # B-1615: stamp the apply BEFORE the RPC for :apply_config. The RPC writes
    # the host env file (the pump's observed_config_hash source) early and only
    # then restarts the guest; SwapBook stamps after it returns. In between, the
    # peer looked converged to the rolling gate and a second replica's
    # apply_config went out 4 s later. Pre-stamping closes that window —
    # `Loop.apply_unconfirmed?/2` holds the next replica until the app is back.
    if action == :apply_config do
      _ =
        ReplicaState.mark_apply_attempted(ctx.project.id, ctx.server.id, placement(ctx), authorize?: false)
    end

    # B-050 Fix 3 / B-5299: serialize actuation per (project, server, placement).
    #
    # Until B-5299 this was a `pg_try_advisory_xact_lock` inside a
    # `Repo.transaction` that wrapped the whole actuation, Fusebox RPC included,
    # bounded at 180 s. The RPCs it wrapped are allowed 300 s (apply_config,
    # apply_version), so any host operation slower than 3 minutes lost its DB
    # connection mid-RPC, failed as `:rollback` with no outcome recorded, and was
    # retried first on the next pass of the serial Loop: on the 2026-12-23 and
    # 2026-12-24 rollouts one project's slow apply_config kept fusebox's
    # apply_version waiting for ~8 minutes. A longer transaction is no fix
    # (Postgres reaps idle transactions after 5 min, B-108).
    #
    # So the fence is a committed ROW lease, as `Maintenance.Dispatcher` did in
    # B-1582: acquire and release are single statements, nothing is held across
    # the RPC, and a node that dies mid-RPC releases the placement when the lease
    # expires. Session advisory locks stay out: they leak under PgBouncer
    # transaction pooling (B-050).
    #
    # B-104 fix 2 still holds: the actuator call catches `raise` AND every
    # `exit`/`throw` (an :rpc brutal-kill, an ownership exit), so a single
    # actuation can never kill the runner without a failure record.
    holder = "#{node()}/#{System.unique_integer([:positive])}"

    case acquire_lease(lock_key, holder, action) do
      :ok ->
        result =
          try do
            invoke(actuator, action, ctx, via)
          after
            release_lease(lock_key, holder)
          end

        {outcome, error_msg} = result

        Logger.info(
          "Reconciler.Dispatch[#{via}]: actuator=#{inspect(actuator)} action=#{action} outcome=#{outcome} project=#{ctx.project.slug} server=#{ctx.server.name} desired=#{slice(ctx.decision.desired_version)}"
        )

        # Stamp `last_apply_attempted_at` (B-089 / bare-metal in-flight
        # guards) and advance the SwapAttempt bookkeeping per manifest
        # §3.4.1. Shared with ReconcilerShadowRun via SwapBook (B-104).
        SwapBook.record_outcome(action, outcome, error_msg, ctx)

        {:ok, outcome, error_msg}

      :held ->
        # B-104 fix 3: :info, not :debug. A leaked/stuck holder silently
        # swallows every re-dispatch — exactly when an operator reading the
        # journal needs this line. Bounded by the per-pair 5s rate limit.
        Logger.info(
          "Reconciler.Dispatch[#{via}]: actuation lease held by another instance project=#{ctx.project.slug} server=#{ctx.server.name} action=#{action} lock_key=#{lock_key}"
        )

        {:not_attempted, :advisory_lock_held}

      {:error, reason} ->
        # B-5299: before, this branch (a failed lock transaction) logged and
        # returned without a record, so the backoff never saw it.
        msg = "lease: #{describe_reason(reason)}"

        Logger.error(
          "Reconciler.Dispatch[#{via}]: actuation lease unavailable (#{msg}) action=#{action} project=#{ctx.project.slug} server=#{ctx.server.name} — recording failure"
        )

        SwapBook.record_outcome(action, :failed, msg, ctx)

        {:failed, msg}
    end
  end

  defp invoke(actuator, action, ctx, via) do
    SwapBook.invoke_one(actuator, action, ctx)
  rescue
    err ->
      Logger.error("Reconciler.Dispatch[#{via}]: actuator raised: #{Exception.message(err)}")
      {:failed, "raised: #{Exception.message(err)}"}
  catch
    kind, reason ->
      Logger.error("Reconciler.Dispatch[#{via}]: actuator #{kind}ed: #{describe_reason(reason)}")
      {:failed, "#{kind}: #{describe_reason(reason)}"}
  end

  # --- the actuation lease (B-5299) --------------------------------------------

  @acquire_lease_sql """
  INSERT INTO actuation_leases (lock_key, holder, action, acquired_at, expires_at)
  VALUES ($1, $2, $3, $4, $5)
  ON CONFLICT (lock_key) DO UPDATE
    SET holder = EXCLUDED.holder,
        action = EXCLUDED.action,
        acquired_at = EXCLUDED.acquired_at,
        expires_at = EXCLUDED.expires_at
    WHERE actuation_leases.expires_at < $4
  RETURNING holder
  """

  @release_lease_sql "DELETE FROM actuation_leases WHERE lock_key = $1 AND holder = $2"

  defp run_lease_query(:acquire, params), do: Repo.query(@acquire_lease_sql, params)
  defp run_lease_query(:release, params), do: Repo.query(@release_lease_sql, params)

  defp lease_sql(:acquire), do: @acquire_lease_sql
  defp lease_sql(:release), do: @release_lease_sql

  # Atomic take-if-free-or-expired: the INSERT wins on an empty row, the UPDATE
  # only when the existing lease has expired. A row back means it is ours.
  defp acquire_lease(lock_key, holder, action) do
    now = DateTime.utc_now()

    case lease_query(:acquire, [
           lock_key,
           holder,
           to_string(action),
           now,
           DateTime.shift(now, second: @lease_ttl_s)
         ]) do
      {:ok, %{num_rows: 1}} -> :ok
      {:ok, %{num_rows: 0}} -> :held
      {:error, reason} -> {:error, reason}
    end
  end

  # Holder-scoped: a release only ever drops OUR lease, never one another
  # instance took over after ours expired. Never raises: the actuation already
  # happened and its outcome must still be recorded.
  defp release_lease(lock_key, holder) do
    case lease_query(:release, [
           lock_key,
           holder
         ]) do
      {:ok, %{num_rows: 1}} ->
        :ok

      {:ok, %{num_rows: 0}} ->
        Logger.warning(
          "Reconciler.Dispatch: lease #{lock_key} of #{holder} was already gone at release (expired and taken over?)"
        )

      {:error, reason} ->
        Logger.error("Reconciler.Dispatch: could not release lease #{lock_key}: #{describe_reason(reason)}")
    end
  end

  # Fixed statements only: the caller names one, it never passes SQL.
  defp lease_query(op, params) do
    case Application.get_env(:ops_center, :dispatch_lease_query) do
      nil -> run_lease_query(op, params)
      fun -> fun.(lease_sql(op), params)
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # B-8: the Loop scheduled this apply_config as a retry after a failed
  # migrate/restart. That failure stopped the start, so nothing is booting and
  # the duplicate guard below would only hold a down app for 300 s.
  defp apply_retry?(%{decision: %{metadata: %{apply_retry: n}}}) when is_integer(n), do: true
  defp apply_retry?(_ctx), do: false

  # B-2023: the placement's replica row has an apply stamp whose app has not
  # heartbeated back yet. Reads the row fresh (a peer node may have stamped it);
  # no row or no stamp means nothing is in flight.
  defp apply_in_flight?(ctx) do
    pid = ctx.project.id
    sid = ctx.server.id
    name = placement(ctx)

    ReplicaState
    |> Ash.Query.filter(project_id == ^pid and server_id == ^sid and placement_name == ^name)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %ReplicaState{} = replica} -> Loop.apply_unconfirmed?(replica, DateTime.utc_now())
      _ -> false
    end
  end

  defp placement(ctx), do: Map.get(ctx, :placement_name) || "default"

  @doc "The placement-scoped fence key. Public so contract tests can hold the exact key a runner will contend on."
  def lock_key(%{project: project, server: server} = ctx) do
    "#{project.id}:#{server.id}:#{placement(ctx)}"
  end

  @doc """
  B-3256: a log- and DB-safe description of whatever an actuation threw,
  exited with or returned as a transaction failure.

  `inspect/1` of the raw reason is never safe here: a failing Ash action inside
  the lock transaction rolls the transaction back by THROWING
  `{DBConnection, ref, %Ash.Changeset{}}`, and that changeset carries every
  attribute being written. On 2026-11-29 that put a capability grant's
  `token_hash` and Cloak-sealed `token_sealed` into VictoriaLogs three times.
  This names the resource, the action and the error messages, never values.
  """
  def describe_reason({DBConnection, _ref, inner}), do: "transaction rolled back: " <> describe_reason(inner)

  def describe_reason(%Ash.Changeset{} = cs), do: describe_ash(cs.resource, cs.action, cs.errors)
  def describe_reason(%Ash.Query{} = q), do: describe_ash(q.resource, q.action, q.errors)

  def describe_reason(%Ash.ActionInput{} = input), do: describe_ash(input.resource, input.action, input.errors)

  def describe_reason(%{__exception__: true} = err), do: first_line(Exception.message(err))

  def describe_reason(reason) do
    reason
    |> inspect(limit: 8, printable_limit: 160)
    |> redact()
    |> String.slice(0, 500)
  end

  defp describe_ash(resource, action, errors) do
    action_name =
      case action do
        %{name: name} -> name
        other -> other
      end

    messages =
      errors
      |> List.wrap()
      |> Enum.map_join("; ", &(&1 |> describe_reason() |> first_line()))

    "#{inspect(resource)}.#{action_name} failed: #{messages}"
  end

  defp first_line(text), do: text |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 300)

  # Backstop for a reason that merely CONTAINS a struct with secret-bearing
  # fields (a changeset nested in a tuple): drop binaries and token/secret fields.
  defp redact(text) do
    text
    |> String.replace(~r/<<[^>]*>>/, "<<…>>")
    |> String.replace(
      ~r/((?:token|secret|password|sealed|key)\w*:\s*)("[^"]*"|[^,}\s]+)/i,
      "\\1[redacted]"
    )
  end

  defp slice(nil), do: "—"
  defp slice(s) when is_binary(s), do: String.slice(s, 0, 12)
end
