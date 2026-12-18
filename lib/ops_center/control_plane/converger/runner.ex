defmodule OpsCenter.ControlPlane.Converger.Runner do
  @moduledoc """
  Drives one `OpsCenter.ControlPlane.Converger` module through the §3.8 loop every
  tick: observe → surface each divergence (always, §1.6) → in `:authoritative`,
  converge (rate-limited) → VERIFY it took → escalate on mismatch. Fully fail-soft:
  a Converger fault is bounded to a logged tick, never crashes the runner.

  Start one per Converger under the supervision tree:

      {OpsCenter.ControlPlane.Converger.Runner, converger: MyConverger}
  """
  use GenServer

  alias OpsCenter.ControlPlane.Converger.DivergenceRecorder, as: Recorder

  require Logger

  def start_link(opts) do
    mod = Keyword.fetch!(opts, :converger)
    GenServer.start_link(__MODULE__, mod, name: Keyword.get(opts, :name, mod))
  end

  @impl true
  def init(mod) do
    schedule(mod.interval_ms())
    {:ok, %{mod: mod, last_converge: %{}, first_seen: %{}}}
  end

  @impl true
  def handle_info(:tick, %{mod: mod} = state) do
    state = run_tick(mod, state)
    schedule(mod.interval_ms())
    {:noreply, state}
  rescue
    e ->
      Logger.debug("Converger #{inspect(state.mod)} tick raised (non-fatal): #{inspect(e)}")
      schedule(state.mod.interval_ms())
      {:noreply, state}
  catch
    _, _ ->
      schedule(state.mod.interval_ms())
      {:noreply, state}
  end

  # Exposed for tests: run exactly one tick's logic against a module + state.
  @doc false
  def run_tick(mod, state) do
    case mod.mode() do
      :disabled ->
        state

      mode ->
        case mod.observe() do
          {:ok, observed} ->
            divergences = mod.diagnose(observed)
            keys = Enum.map(divergences, &key(mod, &1))

            # B-1044: record when each divergence was FIRST seen, and forget the
            # ones that cleared. Done on every node regardless of leadership —
            # it is an observation, not an action, so a leadership change does
            # not restart a divergence's confirmation window on the new leader.
            state = note_seen(state, keys)

            state =
              Enum.reduce(divergences, state, fn divergence, acc ->
                handle(mod, mode, divergence, acc)
              end)

            # Clear rows for divergences that have since resolved. Reached ONLY on a
            # successful observe — an errored tick returns above without sweeping,
            # so "I could not look" can never be recorded as "everything cleared".
            Recorder.sweep(mod.name(), keys)

            state

          {:error, reason} ->
            Logger.debug("Converger #{mod.name()} observe failed: #{inspect(reason)}")
            state
        end
    end
  end

  defp handle(mod, mode, divergence, state) do
    surface(mod, mode, divergence)

    cond do
      mode != :authoritative ->
        Logger.info("Converger #{mod.name()} (shadow): would converge #{inspect(divergence)}")
        state

      not confirmed?(mod, divergence, state) ->
        # B-1044: never converge on the tick that DISCOVERS a divergence. An
        # observation is a sample, and a sample can catch a resource mid-
        # transition — ManagedUnit read `deactivating` while fusebox's meili
        # transport was legitimately restarting the unit, and restarted it again.
        # A class opts in by exporting `confirm_after_ms/0`; the default is 0,
        # which preserves converge-on-first-sight for classes that want it.
        Logger.debug(
          "Converger #{mod.name()}: #{inspect(divergence)} not yet confirmed " <>
            "(< #{confirm_after_ms(mod)}ms since first seen), deferring"
        )

        state

      not may_act?(mod) ->
        # B-1043: §4 invariant 1 — ONE writer per divergence class. Every ops_center
        # replica runs a Runner for every Converger, and `last_converge` lives in
        # this GenServer's state, so the rate limit bounds a NODE, not the fleet.
        # With two replicas the real floor was one converge per divergence per
        # rate_limit_ms *per node*: ManagedUnit restarted meilisearch on a compute host
        # twice in 46 s from two different replicas, and three times in 54 s
        # counting fusebox's own legitimate restart.
        #
        # Surfacing still happens on every node (above) — only ACTING is
        # leader-gated, matching what `DivergenceRecorder` already does for writes.
        # A non-leader that would have converged says so once, at debug, rather
        # than silently: a quiet converger that is quiet for the WRONG reason is
        # the B-772 failure mode this repo has already paid for twice.
        Logger.debug("Converger #{mod.name()}: not leader, skipping converge of #{inspect(divergence)}")

        state

      rate_limited?(mod, divergence, state) ->
        state

      true ->
        act(mod, divergence, state)
    end
  end

  # Convergers act on fleet-wide state through RPC, so exactly one node should
  # drive them — that is the default. A host-local Converger that genuinely must
  # act on every node opts out with `singleton?/0` returning false, and then owns
  # the cross-node coordination its class needs.
  defp may_act?(mod) do
    if function_exported?(mod, :singleton?, 0) and not mod.singleton?() do
      true
    else
      leader?()
    end
  end

  # Overridable so the runner's own tests can drive BOTH sides of the gate. In
  # production this is always `LeaderElection.leader?/0`, which follows the Oban
  # `Global` peer — the same election that already gates `MonitoringTick` and
  # `DivergenceRecorder`'s writes, so this adds no new dependency. It fails
  # CLOSED: if the peer cannot be reached nothing converges, which is the correct
  # direction (a lost election means monitoring dispatch is already down, a much
  # louder problem than a deferred converge).
  defp leader? do
    case Application.get_env(:ops_center, :converger_leader_check) do
      fun when is_function(fun, 0) -> fun.()
      _ -> OpsCenter.Monitoring.LeaderElection.leader?()
    end
  end

  defp act(mod, divergence, state) do
    Logger.warning("Converger #{mod.name()}: converging #{inspect(divergence)}")

    # B-1466 (OTP-03): stamp the attempt BEFORE dispatch. Previously the
    # timestamp was written only on :ok, so a failing converge retried every
    # tick — exactly when repeated restarts/cleanup attempts should be most
    # constrained — and a raise inside verify/2 skipped the stamp too. A
    # failure is still an attempt: the configured rate limit now applies to
    # retries. Limits remain per-process (reset on restart or leadership
    # change); durable cross-handoff accounting for destructive actions is
    # future work.
    state = %{state | last_converge: Map.put(state.last_converge, key(mod, divergence), mono())}

    case mod.converge(divergence) do
      :ok ->
        verify(mod, divergence)
        state

      {:error, reason} ->
        Logger.error("Converger #{mod.name()} converge FAILED #{inspect(divergence)}: #{inspect(reason)}")

        Recorder.converged(mod.name(), key(mod, divergence), :error, reason)
        state
    end
  end

  defp verify(mod, divergence) do
    if function_exported?(mod, :verify, 1) do
      case mod.verify(divergence) do
        :ok ->
          Recorder.converged(mod.name(), key(mod, divergence), :ok)
          :ok

        {:error, reason} ->
          Recorder.converged(mod.name(), key(mod, divergence), :verify_failed, reason)

          # §3.8: a converge that returned :ok but did NOT take is escalated, never
          # assumed successful — the divergence stays open for the next tick.
          Logger.error(
            "Converger #{mod.name()} converge did NOT take (verify failed) #{inspect(divergence)}: #{inspect(reason)}"
          )
      end
    end
  end

  # Surface every divergence (§1.6 — visible before acting). Telemetry so /drift +
  # monitoring can subscribe without coupling the runner to a LiveView.
  defp surface(mod, mode, divergence) do
    :telemetry.execute(
      [:ops_center, :converger, :divergence],
      %{count: 1},
      %{converger: mod.name(), divergence: divergence}
    )

    # Telemetry alone was never read, and handlers do not cross the cluster
    # anyway (B-875). Persist it so /drift and a soak review can see it.
    Recorder.observed(mod.name(), key(mod, divergence), divergence, mode)
  rescue
    _ -> :ok
  end

  defp rate_limited?(mod, divergence, state) do
    case Map.get(state.last_converge, key(mod, divergence)) do
      nil -> false
      last -> mono() - last < rate_limit_ms(mod)
    end
  end

  # Stamp unseen keys, drop keys whose divergence has cleared. Dropping matters:
  # without it a divergence that resolves and later recurs would be converged
  # instantly on its first re-sighting, against a stamp from hours earlier.
  defp note_seen(state, keys) do
    now = mono()
    live = MapSet.new(keys)

    first_seen =
      state.first_seen
      |> Map.filter(fn {k, _} -> MapSet.member?(live, k) end)
      |> then(fn kept -> Enum.reduce(keys, kept, &Map.put_new(&2, &1, now)) end)

    %{state | first_seen: first_seen}
  end

  defp confirmed?(mod, divergence, state) do
    case confirm_after_ms(mod) do
      0 ->
        true

      window ->
        case Map.get(state.first_seen, key(mod, divergence)) do
          # note_seen/2 runs before the handle loop, so a missing stamp means the
          # key was not in this tick's set — treat as unconfirmed rather than
          # converging on a divergence we cannot date.
          nil -> false
          first -> mono() - first >= window
        end
    end
  end

  defp confirm_after_ms(mod) do
    if function_exported?(mod, :confirm_after_ms, 0), do: mod.confirm_after_ms(), else: 0
  end

  defp key(mod, divergence) do
    if function_exported?(mod, :divergence_key, 1),
      do: mod.divergence_key(divergence),
      else: divergence
  end

  defp rate_limit_ms(mod) do
    if function_exported?(mod, :rate_limit_ms, 0),
      do: mod.rate_limit_ms(),
      else: mod.interval_ms()
  end

  defp mono, do: System.monotonic_time(:millisecond)
  defp schedule(ms), do: Process.send_after(self(), :tick, ms)
end
