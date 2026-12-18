defmodule OpsCenter.ControlPlane.Convergers.HostStorage do
  @moduledoc """
  B-630: a host-storage Converger (manifest §2.12 / §3.8) — the pressure-triggered
  BACKSTOP for the meili ZFS-transport snapshot GC.

  ## Why a backstop

  The build box's base-snapshot GC (`MeiliReplication.run_base_gc/2`) already runs
  EVERY transport cycle — but it lives INSIDE `MeiliReplicationTick`. When that
  tick stalls (a build host under memory pressure, 2026-07-15), GC stalls with it, and
  `@meili-<hwm>` snapshots pile unbounded — 130 GiB filled the pool, cascaded to
  VictoriaLogs-down and a 44 GiB rsyslog pre-OOM, and was cleared by hand. This
  Converger closes that loop: on its OWN schedule, independent of the tick, when
  the build box is under genuine storage pressure AND the proven keep-policy says
  snapshots are destroyable, it runs the SAME GC pass. A dead tick can no longer
  let the pool fill silently.

  ## The loop (§3.8)

  * OBSERVE — the build server's latest `HostFact` row (the B-434 pushed pool /
    meili-mount pressure scalars). Cheap DB read; no RPC when healthy.
  * DIAGNOSE — only if the build box is UNDER PRESSURE, take a read-only
    `MeiliReplication.gc_preview/0` (the confirmed-base reads + `gc_plan` +
    `safe?`, destroying nothing). A non-empty `destroy` list under pressure is the
    divergence: the per-cycle GC is behind and it matters.
  * CONVERGE — `MeiliReplication.run_gc_now/0`. Identical policy + `safe?` re-check
    as the per-cycle GC (it delegates to `run_base_gc/2`), so it can NEVER destroy
    a confirmed base / break an incremental chain, even racing the tick.
  * VERIFY — re-preview; the previously-destroyable snapshots must be gone.

  ## Safety

  Gated by `:host_storage_converger_mode` (`:disabled | :shadow | :authoritative`),
  default `:shadow`: observe + surface + LOG the would-destroy set, act on nothing.
  The whole destructive risk lives at graduation — the shadow logs are exactly how
  you confirm the would-destroy set only ever names snapshots `gc_plan` already
  deems safe (never a serving/base hwm) before flipping to `:authoritative`. The
  converge itself reuses the tested keep-policy; it invents none.
  """

  @behaviour OpsCenter.ControlPlane.Converger

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.MeiliReplication
  alias OpsCenter.Domain.HostFact

  require Logger

  # A fact older than this is stale — don't act on it (the pump is ~60s).
  @stale_after_seconds 600
  # Build-box pressure gates the backstop: it only fires when storage is genuinely
  # filling, so it stays a backstop (not a second primary GC churning every tick).
  @pool_cap_pressure_pct 85
  @meili_mount_pressure_pct 90

  @impl true
  def name, do: :host_storage

  @impl true
  def interval_ms, do: to_timeout(minute: 5)

  @impl true
  def rate_limit_ms, do: to_timeout(minute: 10)

  @impl true
  def mode, do: Application.get_env(:ops_center, :host_storage_converger_mode, :shadow)

  @impl true
  def divergence_key(%{server: server}), do: {:host_storage, server}

  @impl true
  def observe do
    build = MeiliReplication.build_server()

    # `authorize?: false` is REQUIRED (B-767, 2026-07-28): HostFact's first policy
    # is `authorize_if actor_present()` under `access_type :strict`, and a Converger
    # tick has no actor. Without this, `Ash.read/1` returned {:error, Forbidden} on
    # EVERY tick since B-630 shipped — so this backstop has never once observed a
    # fact, and `under_pressure?/1` has never been reached. It was silently inert
    # through exactly the disk-full class it exists to catch. Found by rpc'ing
    # `observe/0` in prod; shadow-mode silence looks identical to "nothing to do".
    case SafeRead.read(HostFact, authorize?: false) do
      {:ok, rows} ->
        {:ok, %{build: build, fact: Enum.find(rows, &(&1.server_name == build))}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def diagnose(%{build: build, fact: fact}) do
    if under_pressure?(fact) do
      diagnose_from(true, MeiliReplication.gc_preview(), build)
    else
      []
    end
  end

  @impl true
  def converge(%{server: _server, destroy: destroy}) do
    destroyed = MeiliReplication.run_gc_now()

    Logger.warning(
      "HostStorage converger: build-box GC destroyed #{length(destroyed)} snapshot(s) " <>
        "(planned #{length(destroy)}): #{inspect(destroyed)}"
    )

    :ok
  rescue
    e -> {:error, e}
  end

  @impl true
  def verify(%{server: _server}) do
    case MeiliReplication.gc_preview() do
      {:ok, %{destroy: []}} -> :ok
      {:skip, _} -> :ok
      {:ok, %{destroy: remaining}} -> {:error, {:still_destroyable, remaining}}
    end
  rescue
    e -> {:error, e}
  end

  # ---- pure decision core (tested) ----

  @doc """
  True iff the build box's host-facts row shows genuine storage pressure — a
  breached pool-capacity OR meili-mount threshold on a FRESH fact. A nil/stale
  fact is never pressure (fail-safe: no fact → no destructive backstop).
  """
  @spec under_pressure?(map() | nil) :: boolean()
  def under_pressure?(%{collected_at: %DateTime{} = ts} = fact) do
    fresh? = DateTime.diff(DateTime.utc_now(), ts, :second) < @stale_after_seconds

    fresh? and
      ((fact.worst_pool_cap_pct || 0) >= @pool_cap_pressure_pct or
         (fact.meili_mount_pct || 0) >= @meili_mount_pressure_pct)
  end

  def under_pressure?(_), do: false

  @doc """
  From the pressure verdict + a `gc_preview/0` result, the divergences. Only a
  pressured build box with a non-empty (safe) destroy set diverges; a `:skip`
  preview (a base read failed, or the plan was unsafe) yields NOTHING — the
  backstop defers to the per-cycle GC's caution rather than force anything.
  """
  @spec diagnose_from(boolean(), {:ok, map()} | {:skip, term()}, String.t()) :: [map()]
  def diagnose_from(false, _preview, _server), do: []
  def diagnose_from(true, {:ok, %{destroy: []}}, _server), do: []

  def diagnose_from(true, {:ok, %{destroy: destroy, keep: keep}}, server),
    do: [%{server: server, destroy: destroy, keep: keep}]

  def diagnose_from(true, {:skip, _reason}, _server), do: []
end
