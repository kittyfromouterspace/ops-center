defmodule OpsCenter.ControlPlane.Convergers.PgBouncerPool do
  @moduledoc """
  B-2252: restart a host's PgBouncer when its pool for a database is **wedged**,
  meaning it holds zero leader connections while that host runs live replicas of
  the project and other hosts hold connections for the same database. This is the
  action half of `Rules.PgBouncerPoolWedged`. The detection core is
  `OpsCenter.Monitoring.PgBouncerPools`.

  On 2026-10-24 a compute host's example_app pool sat in this state for 22 hours, and
  recovery was one `systemctl restart pgbouncer` nobody was there to run. Same
  shape as B-827 (a build host's haproxy failed for a week): a condition a rule can
  detect but only a human can fix is a reconciliation gap (manifest §2.12).

  ## The loop (§3.8)

  * OBSERVE — the leader's `pg_stat_activity` per `(datname, client_addr)`, the
    fresh `ReplicaState` rows, and the Patroni leader name.
  * DIAGNOSE — `PgBouncerPools.wedged/2`, one divergence per HOST (a restart
    fixes every database on it at once).
  * CONVERGE — `Fusebox.Systemd.action(:restart, "pgbouncer")` over Fusebox RPC,
    only if the host's fusebox advertises pgbouncer as restartable (sudo-probed,
    B-1049).
  * VERIFY — the LOWEST truth, not systemd: poll the leader until the host's
    pooler holds backends for the wedged database again. `is_active` would say
    "fine" about a pooler that is up and still wedged, which is the exact state
    this converger exists for.

  ## Fences

  * Gated by `:pgbouncer_pool_converger_mode`, default `:authoritative`.
  * **Blind is not quiet.** If the role cannot see other roles' `client_addr`
    (no `pg_read_all_stats`), every host would read 0. `diagnose/1` returns
    nothing (the rule raises the visibility finding).
  * **No leader view, no tick.** Loopback rows (the leader's own pooler) cannot be
    attributed without it, and the leader host would look wedged.
  * **One host at a time.** Several hosts wedged in the same tick points at the
    leader or the mesh. Restarting poolers fleet-wide would turn a DB problem into a
    fleet-wide blip and fix nothing, so `fleet_wide?` divergences are not converged.
  * **Confirmed for 5 minutes** (`confirm_after_ms/0`) before acting. A freshly
    booted VM's pool fills within seconds; 5 minutes of zero is not a boot.
  * **Bounded:** one restart per host per 30 min, at most #{3} per divergence. A
    pooler that does not recover from three spaced restarts needs a human.
  * **Only the leader converges** (Runner `singleton?/0` default).
  """

  @behaviour OpsCenter.ControlPlane.Converger

  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring.PgBouncerPools
  alias OpsCenter.Topology

  require Logger

  @unit "pgbouncer"
  @rpc_timeout_ms 30_000
  @max_attempts 3
  @attempts_table :pgbouncer_pool_converger_attempts
  @verify_timeout_ms 45_000
  @verify_poll_ms 3_000

  @impl true
  def name, do: :pgbouncer_pool

  @impl true
  def interval_ms, do: to_timeout(minute: 1)

  @impl true
  def confirm_after_ms, do: to_timeout(minute: 5)

  @impl true
  def rate_limit_ms, do: to_timeout(minute: 30)

  @impl true
  def mode, do: Application.get_env(:ops_center, :pgbouncer_pool_converger_mode, :authoritative)

  @impl true
  def divergence_key(%{server: server}), do: {:pgbouncer_pool, server}

  @impl true
  def observe, do: PgBouncerPools.observe()

  @impl true
  def diagnose(observed) do
    divergences = diagnose_from(observed)
    prune_attempts(Enum.map(divergences, &divergence_key/1))
    Enum.reject(divergences, &exhausted?/1)
  end

  @doc """
  Pure: the convergeable wedged hosts. Blind → nothing; several hosts at once →
  nothing (see "One host at a time"). Public for tests.
  """
  @spec diagnose_from(map()) :: [map()]
  def diagnose_from(%{visible?: false}), do: []

  def diagnose_from(%{counts: counts, expected: expected}) do
    counts
    |> PgBouncerPools.wedged(expected)
    |> Enum.reject(fn w ->
      if w.fleet_wide? do
        Logger.warning(
          "PgBouncerPool converger: #{w.server} reads wedged but so do other hosts — " <>
            "suspect the leader/mesh, not restarting poolers fleet-wide"
        )
      end

      w.fleet_wide?
    end)
  end

  def diagnose_from(_), do: []

  @impl true
  def converge(%{server: server, databases: dbs} = divergence) do
    with :ok <- permitted(server) do
      bump_attempts(divergence_key(divergence))

      case rpc(server, [:restart, @unit]) do
        :ok ->
          Logger.warning(
            "PgBouncerPool converger: restarted pgbouncer on #{server} — pool(s) " <>
              "#{Enum.join(dbs, ", ")} held 0 leader connections while peers held theirs"
          )

          :ok

        other ->
          {:error, {:restart_failed, other}}
      end
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def verify(%{server: server, databases: [db | _]}) do
    deadline = System.monotonic_time(:millisecond) + @verify_timeout_ms
    await_backends(server, db, deadline)
  end

  defp await_backends(server, db, deadline) do
    case PgBouncerPools.backends_from(server, db) do
      {:ok, n} when n > 0 ->
        :ok

      other ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:pool_still_empty, server, db, other}}
        else
          Process.sleep(@verify_poll_ms)
          await_backends(server, db, deadline)
        end
    end
  end

  # Ask the host's fusebox, never a mirror (B-850), whether it may restart
  # pgbouncer. `allowed_services/0` is sudo-probed (B-1049); a host that cannot be
  # asked declines.
  defp permitted(server) do
    case FirecrackerManager.fusebox_rpc(
           Topology.fusebox_node(server),
           Fusebox.Systemd,
           :allowed_services,
           [],
           @rpc_timeout_ms
         ) do
      list when is_list(list) ->
        if @unit in list, do: :ok, else: {:error, {:not_restartable_by_fusebox, @unit, server}}

      other ->
        {:error, {:allow_list_unreadable, server, other}}
    end
  end

  defp rpc(server, args) do
    FirecrackerManager.fusebox_rpc(
      Topology.fusebox_node(server),
      Fusebox.Systemd,
      :action,
      args,
      @rpc_timeout_ms
    )
  end

  # ---- attempt budget (same shape as Convergers.ManagedUnit) ----

  defp table do
    case :ets.whereis(@attempts_table) do
      :undefined -> :ets.new(@attempts_table, [:named_table, :set, :public])
      tid -> tid
    end
  end

  defp bump_attempts(key), do: :ets.update_counter(table(), key, 1, {key, 0})

  defp exhausted?(divergence) do
    key = divergence_key(divergence)

    case :ets.lookup(table(), key) do
      [{^key, n}] when n >= @max_attempts ->
        Logger.warning(
          "PgBouncerPool converger: #{inspect(key)} has had #{n} restarts without recovering — " <>
            "not restarting again; this needs a human (alert stays open)"
        )

        true

      _ ->
        false
    end
  end

  defp prune_attempts(current_keys) do
    live = MapSet.new(current_keys)

    table()
    |> :ets.tab2list()
    |> Enum.each(fn {key, _n} ->
      if !MapSet.member?(live, key), do: :ets.delete(table(), key)
    end)
  end
end
