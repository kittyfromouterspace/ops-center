defmodule OpsCenter.ControlPlane.Reconciler.Dispatch do
  @moduledoc """
  B-1462 steps 1–2: ONE actuator-dispatch boundary for the reconciler —
  the reactive Loop, the fallback worker (ReconcilerShadowRun), manual
  operations and repair jobs all dispatch through here.

  What this boundary guarantees today (extracted verbatim from
  `Reconciler.Loop.invoke_actuator/2`, which had been the only safe
  dispatch path — the fallback previously called `SwapBook.invoke_one/3`
  directly with NO fence and a hardcoded "default" placement):

  * **Placement-scoped fence** — `pg_try_advisory_xact_lock` keyed
    `project:server:placement` (B-410: per-placement, so co-located
    placements actuate independently and cannot starve each other).
    Transaction-scoped (the only correct form under PgBouncer
    transaction pooling — a session-scoped lock leaks across pooled
    backends). BOTH runners now contend on the same key, so a reactive
    dispatch and a fallback dispatch of one placement serialize.
  * **Durable attempt before the fence** — `SwapBook.ensure_attempt_open/2`
    runs BEFORE the lock transaction, so the audit row does not share
    fate with a dispatch that dies mid-transaction (B-111).
  * **Catch-everything dispatch** — a `raise`/`exit` mid-actuation
    (180s txn timeout, DBConnection ownership exit, :rpc brutal-kill)
    is recorded as a failed outcome instead of killing the runner
    (B-104 fix 2).

  Deliberately NOT in this extraction yet (ticket steps 1.4/1.5, next
  increment): calling the actuator OUTSIDE the broad lock transaction,
  and refusing `record_outcome` when the attempt generation rotated
  while the actuator ran. Today the lock transaction wraps the
  actuation (as the Loop always did) and the outcome is recorded after
  it ends — identical to the pre-extraction Loop behaviour, now shared
  by both runners.
  """

  alias Ecto.Adapters.SQL
  alias OpsCenter.ControlPlane.Reconciler.Actuator
  alias OpsCenter.ControlPlane.Reconciler.Loop
  alias OpsCenter.ControlPlane.Reconciler.SwapBook
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Repo

  require Ash.Query
  require Logger

  # Generous bound for the lock-holding transaction: it wraps the actuation
  # incl. the Fusebox RPC (longest is apply_version). Must exceed that RPC.
  @actuator_lock_txn_timeout 180_000

  @doc """
  Dispatch `action` for `ctx` (the shared actuator context — same shape
  `Reconciler.Loop.build_actuator_ctx/2` and the fallback build).

  Returns `{:ok, outcome, error_msg}` (`outcome` in `[:ok, :failed]`),
  or `{:not_attempted, reason}` when the placement fence was held.
  """
  def dispatch(action, ctx, opts \\ []) do
    via = Keyword.get(opts, :via, "dispatch")

    if action == :apply_config and apply_in_flight?(ctx) do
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

    # B-050 Fix 3 / 2026-06-03: serialize actuation per (project, server, placement)
    # with a TRANSACTION-scoped advisory lock. `pg_try_advisory_xact_lock`
    # auto-releases when this transaction ends, on the SAME backend — the only
    # correct form under PgBouncer transaction pooling. A session-scoped
    # `pg_advisory_lock` leaks: acquire and release land on different pooled
    # backends, so the lock is never released and silently blocks all future
    # actuation of that pair (an old host's fusebox was stuck this way). The
    # transaction wraps the whole actuation incl. the Fusebox RPC; the
    # control plane is low-volume so holding one connection is acceptable.
    #
    # B-104 fix 2: both try blocks `catch kind, reason` — not just `rescue`.
    # An `exit` (the 180s transaction timeout, a DBConnection ownership
    # exit, an :rpc brutal-kill) used to propagate and kill the runner with
    # zero failure record while Fusebox had already received the RPC —
    # reality advanced, the control plane recorded nothing (the 2026-06-07
    # example_app swap_start_new that vanished mid-dispatch). A control loop
    # that dies on a single actuation is the opposite of self-healing
    # (manifest §5.1 #9). The inner catch keeps the lock transaction
    # committing cleanly; the outer catch covers exits from the
    # transaction machinery itself.
    txn =
      try do
        Repo.transaction(
          fn ->
            case SQL.query!(
                   Repo,
                   "SELECT pg_try_advisory_xact_lock(hashtext($1::text))",
                   [lock_key]
                 ) do
              %{rows: [[true]]} ->
                try do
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

              %{rows: [[false]]} ->
                :lock_not_acquired
            end
          end,
          timeout: @actuator_lock_txn_timeout
        )
      catch
        kind, reason ->
          {:dispatch_died, kind, reason}
      end

    case txn do
      {:ok, :lock_not_acquired} ->
        # B-104 fix 3: :info, not :debug. A leaked/stuck lock-holder
        # transaction silently swallows every re-dispatch — exactly when
        # an operator reading the journal needs this line. Bounded by the
        # per-pair 5s rate limit, so the volume is harmless.
        Logger.info(
          "Reconciler.Dispatch[#{via}]: advisory lock held by another instance project=#{ctx.project.slug} server=#{ctx.server.name} action=#{action} lock_key=#{lock_key}"
        )

        {:not_attempted, :advisory_lock_held}

      {:ok, {outcome, error_msg}} ->
        Logger.info(
          "Reconciler.Dispatch[#{via}]: actuator=#{inspect(actuator)} action=#{action} outcome=#{outcome} project=#{ctx.project.slug} server=#{ctx.server.name} desired=#{slice(ctx.decision.desired_version)}"
        )

        # Stamp `last_apply_attempted_at` (B-089 / bare-metal in-flight
        # guards) and advance the SwapAttempt bookkeeping per manifest
        # §3.4.1. Shared with ReconcilerShadowRun via SwapBook (B-104).
        SwapBook.record_outcome(action, outcome, error_msg, ctx)

        {:ok, outcome, error_msg}

      {:dispatch_died, kind, reason} ->
        msg = "#{kind}: #{describe_reason(reason)}"

        Logger.error(
          "Reconciler.Dispatch[#{via}]: actuator dispatch died (#{msg}) action=#{action} project=#{ctx.project.slug} server=#{ctx.server.name} — recording failure, runner survives"
        )

        # Best-effort error record on the open SwapAttempt; record_outcome
        # never raises (the DB may be the thing that just exited).
        SwapBook.record_outcome(action, :failed, msg, ctx)

        {:failed, msg}

      {:error, reason} ->
        Logger.warning("Reconciler.Dispatch[#{via}]: actuator transaction failed: #{describe_reason(reason)}")

        {:failed, "txn: #{describe_reason(reason)}"}
    end
  end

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
