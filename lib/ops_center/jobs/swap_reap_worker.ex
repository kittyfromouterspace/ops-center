defmodule OpsCenter.Jobs.SwapReapWorker do
  @moduledoc """
  B-445 §D10: stop the OUTGOING VM off the reconciler tick.

  ## Why the reap moved, and what the win actually is

  The ticket's premise was wall-time ("saves ~30-90s per deploy"). Measured
  2026-07-29 over 7 days of non-shadow dispatches, windowed per
  `(project, server, placement)` — the only correct partition, since
  co-located placements swap concurrently and a project-wide window makes
  one placement's reap absorb another's:

      swap_reap_old → next decision   p50 5s / p90 34s / max 246s   (n=292)

  So the wall-time saving is ~5s per replica, ~40s on an 8-replica example_app
  deploy. Real, but not the headline.

  **The headline is that the reap was a blocking RPC inside the actuation
  transaction.** `Reconciler.Loop.invoke_actuator/2` wrapped every dispatch in
  a `Repo.transaction` holding `pg_try_advisory_xact_lock` (until B-5299) and a pooled
  connection, bounded at 180s, and `Actuators.Fusebox.swap_reap/2` is a
  30s-timeout `:rpc.call` inside it. Of those 292 dispatches **14 failed and
  50 were retried on a later tick** — a failure-prone, connection-holding
  call sitting in the control loop for pure cleanup that blocks nothing
  traffic-side. Moving it out is a robustness change that happens to also
  save a few seconds.

  Beware the number in `VmStartStep`'s moduledoc (`swap_reap_old 13.9s /
  380.0s`): that is drain+reap, not reap. `swap_attempts.phase` never
  reaches `:swap_reap_old` (257 of 258 converged attempts record
  `swap_drain`, because drain expiry decides the reap without persisting a
  phase), so any per-phase reading of "reap" is really measuring the drain
  that precedes it — and for example_app that drain is `drain_when_idle`
  waiting on the indexer, bounded by `max_drain_seconds` at 3600s.

  ## Only `:swap_reap_old` is async

  `SwapBook.invoke_one/3` routes four other actions through the same Fusebox
  primitive. None of them may become async:

    * `:swap_rollback` — the failure path. It stops the NEW, bad VM. Deferring
      it would leave a known-unhealthy VM running while the control plane
      calls the swap over.
    * `:recreate_app_dead`, `:recreate_app_verdict` — self-heal. The stop IS
      the remediation; the next tick depends on seeing the VM gone.
    * `:unplace` — its success deletes the `ReplicaState` row
      (`SwapBook.record_outcome/4`), so outcome and bookkeeping must stay in
      the same breath.

  ## What ending the attempt early costs

  The swap attempt now ends `:converged` before the old VM is actually
  stopped, which is the point — the rolling gate releases the next server
  sooner. Two consequences, both deliberate:

  1. **A fast redeploy can transiently run three VMs** (old, current,
     incoming) instead of two, where today the old one is always gone first.
     Host-global OOM from swap doubling has killed a VM on this fleet before
     (2026-06-24, example_app_build). The window is narrow — the job is
     enqueued with no delay and a new VM takes ~140s to boot — but it is not
     zero, and it is why this job must not be given a scheduled delay.
  2. **A permanently-failed reap leaks a VM.** Oban retries
     `@max_attempts` times with backoff; past that the job is discarded and
     `OpsCenter.Jobs.OrphanVmReaper` is the backstop — a VM running a hash
     that is neither `desired_version` nor any open attempt's
     `previous_version` is exactly its detection predicate, and after the
     attempt ends that is precisely this VM's state. Note that reaper
     *alerts* and does not stop anything, so an exhausted reap needs an
     operator. That is a real (bounded) regression from today's
     retry-on-next-tick, and the reason `enqueue/2` fails CLOSED: if the
     Oban insert itself fails, the caller reaps synchronously instead.

  Disable with `config :ops_center, :async_swap_reap, false` — the reap goes
  back to running inline on the tick, no other behaviour changes.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 10,
    # One pending reap per (project, server, placement, version). A swap that
    # re-decides `:swap_reap_old` on a later tick (50 of 292 did) must not
    # stack a second job for the same VM.
    unique: [
      period: 3600,
      states: :incomplete,
      keys: [:project_id, :server_id, :placement_name, :version]
    ]

  alias OpsCenter.ControlPlane.Reconciler.Actuator
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Server

  require Logger

  @doc """
  Enqueue the stop of `version` for this swap's (project, server, placement).

  Returns `{:ok, job}` or `{:error, reason}`. The caller MUST treat an error
  as "do it synchronously instead" — a dropped reap is a leaked VM, and a
  silent one is the failure-looks-like-success class this codebase keeps
  paying for.
  """
  @spec enqueue(map(), String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(ctx, version) when is_binary(version) do
    %{
      project_id: ctx.project.id,
      server_id: ctx.server.id,
      placement_name: Map.get(ctx, :placement_name) || "default",
      version: version,
      project_slug: ctx.project.slug,
      server_name: ctx.server.name
    }
    |> new()
    |> Oban.insert()
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args, attempt: attempt, max_attempts: max}) do
    %{
      "project_id" => project_id,
      "server_id" => server_id,
      "placement_name" => placement_name,
      "version" => version
    } = args

    with {:ok, project} <- fetch(Project, project_id),
         {:ok, server} <- fetch(Server, server_id) do
      ctx = %{project: project, server: server, placement_name: placement_name}

      case Actuator.configured().swap_reap(ctx, version) do
        :ok ->
          Logger.info(
            "SwapReapWorker: reaped project=#{project.slug} server=#{server.name} " <>
              "placement=#{placement_name} version=#{String.slice(version, 0, 12)} attempt=#{attempt}"
          )

          :ok

        {:ok, _} ->
          :ok

        {:error, reason} ->
          log_failure(project.slug, server.name, placement_name, version, reason, attempt, max)
          {:error, reason}
      end
    else
      # A project or server that no longer exists cannot be reaped and never
      # will be. Discard rather than burn 10 attempts on it.
      {:error, :not_found} = err ->
        Logger.error(
          "SwapReapWorker: giving up — project_id=#{project_id} server_id=#{server_id} no longer exist. " <>
            "The VM running #{String.slice(version, 0, 12)} (if any) is now OrphanVmReaper's problem."
        )

        {:cancel, err}
    end
  end

  # The last attempt gets an error-level line naming the backstop, because
  # after this the only thing standing between a leaked VM and nobody
  # noticing is OrphanVmReaper's alert.
  defp log_failure(slug, server, placement, version, reason, attempt, max) when attempt >= max do
    Logger.error(
      "SwapReapWorker: EXHAUSTED after #{attempt} attempts — project=#{slug} server=#{server} " <>
        "placement=#{placement} version=#{String.slice(version, 0, 12)} reason=#{inspect(reason)}. " <>
        "The outgoing VM is still running and the swap already converged; it will surface as an " <>
        "orphan (OrphanVmReaper alerts, does NOT stop it). Stop it via `fusebox-ctl stop` or /drift."
    )
  end

  defp log_failure(slug, server, placement, version, reason, attempt, max) do
    Logger.warning(
      "SwapReapWorker: attempt #{attempt}/#{max} failed — project=#{slug} server=#{server} " <>
        "placement=#{placement} version=#{String.slice(version, 0, 12)} reason=#{inspect(reason)}"
    )
  end

  defp fetch(resource, id) do
    case Ash.get(resource, id, authorize?: false) do
      {:ok, record} -> {:ok, record}
      _ -> {:error, :not_found}
    end
  end
end
