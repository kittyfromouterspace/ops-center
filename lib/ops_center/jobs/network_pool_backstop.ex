defmodule OpsCenter.Jobs.NetworkPoolBackstop do
  @moduledoc """
  Periodic backstop that keeps every `(project, server)` pool present and
  correctly sized (B-463).

  `ServerNetworkPool` rows used to be hand-managed: a project onboarded without a
  pool fell through to Fusebox's unreserved IP self-derive and collided on the
  fc-bridge (the B-463 / B-079 class), and a co-located project's pool had to be
  widened by hand when its `/29` overran. This worker runs the same idempotent
  reconciliation the onboarding backfill does — create missing pools, widen
  under-sized ones — so a pool never silently drifts out of shape and a fresh
  ops_center DB self-heals to the correct topology.

  Idempotent and non-destructive (never shrinks or deletes). On a healthy fleet
  it is a no-op: every pool resolves to `:unchanged`. See
  `OpsCenter.ControlPlane.NetworkPoolPlanner` for the sizing rule.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.ControlPlane.NetworkPoolPlanner

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    case NetworkPoolPlanner.reconcile_all() do
      {:ok, results} ->
        changed = Enum.filter(results, fn {action, _} -> action in [:created, :widened] end)
        problems = Enum.filter(results, fn {action, _} -> action in [:skipped, :error] end)

        Enum.each(changed, fn {action, desc} ->
          Logger.warning("NetworkPoolBackstop #{action}: #{desc}")
        end)

        Enum.each(problems, fn {action, desc} ->
          Logger.warning("NetworkPoolBackstop #{action}: #{desc}")
        end)

        if changed == [] and problems == [] do
          Logger.debug("NetworkPoolBackstop: all #{length(results)} pool(s) correctly sized")
        end

        :ok

      {:error, reason} ->
        Logger.warning("NetworkPoolBackstop: could not read base data — #{inspect(reason)}")
        :ok
    end
  end
end
