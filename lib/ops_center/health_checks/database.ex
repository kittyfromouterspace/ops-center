defmodule OpsCenter.HealthChecks.Database do
  @moduledoc """
  Observability-only database check for `/health`.

  Written 2026-05-25 alongside the ops_center_runtime 0.5.0 informational-checks
  fix, but never registered — `config :ops_center_runtime, health_checks: []`
  still carried the pre-0.5.0 reasoning. Registered 2026-07-27.

  ## This must never affect the HTTP status

  Registered with `custom_checks_mode: :informational`, so the result appears
  in the response body's `checks` map and does **not** influence the
  top-level `status` or the HTTP code. Playbook P6 is unchanged: `/health`'s
  status answers "is Phoenix bound?" and nothing else.

  That is not stylistic. On 2026-05-18 a DB check folded into the status
  meant one Patroni failover blip flipped `/health` to 503, HAProxy marked
  the backend DOWN, and users got 5xx for the rebind window. If this check
  ever starts affecting the status code, it reproduces that outage.

  ## Why register it at all

  On 2026-07-26 the control plane was blind for ~8 minutes — heartbeat
  ingestion stopped fleet-wide, API-key auth failed closed — while `/health`
  returned 200 throughout, because it does not touch the database. Every
  external signal said healthy.

  This does not fix that on its own (nothing scrapes the body); it makes the
  state visible to anything that looks. The detector that should *page* has
  to live outside the pool it reports on, or it fails silently exactly when
  needed — `HeartbeatWatchdog` could not run during that incident because it
  is an Oban worker on the pool that was exhausted.
  """

  @behaviour OpsCenter.Runtime.HealthCheck

  # HAProxy polls /health every 5s with a 3s timeout (see
  # infrastructure/runbooks/host-services.md). Stay well inside that: an
  # unbounded query here would let a wedged database turn a liveness probe
  # into a pile of stuck processes on every host.
  @timeout_ms 2_000

  @impl true
  def name, do: "database"

  @impl true
  def check do
    task = Task.async(fn -> query() end)

    case Task.yield(task, @timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      # A timeout IS the interesting signal — it is what pool exhaustion
      # looks like from outside, and it is the state that was invisible on
      # 2026-07-26.
      nil -> {:error, "database: no response within #{@timeout_ms}ms (pool exhausted?)"}
    end
  end

  defp query do
    case Ecto.Adapters.SQL.query(OpsCenter.Repo, "SELECT 1", []) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, "database: #{describe(reason)}"}
    end
  rescue
    e -> {:error, "database: #{describe(e)}"}
  catch
    # A checkout timeout exits rather than raising; without this the Task
    # crashes and the check reports a timeout instead of the real reason.
    :exit, reason -> {:error, "database: exited — #{inspect(reason)}"}
  end

  defp describe(%{__exception__: true} = e), do: Exception.message(e)
  defp describe(other), do: inspect(other)
end
