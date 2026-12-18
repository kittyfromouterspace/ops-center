defmodule OpsCenter.ControlPlane.Convergers.PlacementOrphan do
  @moduledoc """
  B-1011 (and its 17-day-earlier rediscovery target, B-696): reap `Placement` rows
  the composition no longer declares. On the B-628 Converger seam (§2.12).

  ## The gap this closes

  `Composition.apply_plan/2` creates, updates AND removes placements, is correct,
  and is tested — and has **zero production callers**. The only writer that ever
  ran in production is `PlacementBackfill.run/0`, a one-shot, upsert-only pass with
  no destroy path. So the readers were switched over to `Placement` and the writer
  never was, and every role migration leaves its old rows behind forever.

  Measured on 2026-08-08: example_app's `build` and `parse` moved a build host → a build host;
  the new rows were added, the old ones never removed. `EnvBuilder.placement_cluster_map/3`
  maps over `Placement.for_project!`, so `CLUSTER_NODES` carried **8 entries for a
  6-node composition** — two addresses no VM has ever held. Downstream, B-1007's
  quorum gate used that count as its denominator, required 8 of 6, and stalled every
  L1 write for an hour.

  ## Scope — deliberately ONLY the `remove` bucket

  This converger does not create and does not update, even though `apply_plan/2`
  can. That is not timidity, it is the finding B-696 recorded and this ticket did
  not: **the live placements have drifted AWAY from the composition on purpose.**
  Verified in production 2026-08-08, the `update` bucket would have:

    * `a build host/build` — cpu 8 → 4, memory 49152 → 24576 MB, `MEILI_INDEXING_QUEUE_LIMIT`
      10 → 1, `MEILI_INDEXING_CHUNK_SIZE` 25 → 10, dropping `OBJECT_STORE_POOL_SIZE=120`.
      That is the sole sharded indexer, on the node with the B-416 OOM history.
    * `a build host/compute` — `version_pinned` false → true.
    * `a build host/parse` — `MEILISEARCH_SERVERS` "server6,server7" → "server7".

  A blanket apply is a loaded gun. Which side is authoritative — the composition or
  the hand-tuning — is a domain decision for an operator (B-696 step 1), and it must
  be settled by folding the intended values back into the composition BEFORE any
  create/update convergence is wired. Until then this module surfaces those counts
  every tick and touches none of them.

  Removal is safe in a way update is not: an orphan row has, by the gates below, no
  VM behind it. Nothing is running to disturb.

  ## Gates — ALL must hold before a row is a candidate

    * the composition declares it no longer exists (it is in `plan.remove`), AND
    * its server was actually COVERED by the kernel-truth scan — a host we could not
      reach is never assumed empty (fail-safe, mirrors `StaleReplicaReaper`), AND
    * NO running VM on that server carries this placement's name, by the exact
      `<slug>-<placement>-<hash12>` / `<slug>-<hash12>` scheme the actuator predicts
      (`vm_belongs?/3` — a `default` placement must not match `<slug>-build-<hash>`), AND
    * it is not the project's last remaining placement.

  ## Consequence worth knowing before graduating it

  Removing a row changes `CLUSTER_NODES`, which changes `desired_config_hash`, which
  makes the reconciler dispatch `apply_config` to every replica of that project — a
  fleet-wide restart of the project. That is the point (the stale peers go away), but
  it is not free, so it should be flipped deliberately rather than drifted into.

  ## Safety

  Gated by `:placement_orphan_converger_mode` (`:disabled | :shadow | :authoritative`),
  default `:shadow`: log the would-remove set and the un-converged create/update
  drift, delete nothing. `verify/1` re-reads the row (§3.8 — never assume the delete
  took).
  """

  @behaviour OpsCenter.ControlPlane.Converger

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.Composition
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Domain.Project
  alias OpsCenter.Fleet.FuseboxNodes
  alias OpsCenter.RunningVms

  require Logger

  @impl true
  def name, do: :placement_orphan

  @impl true
  def interval_ms, do: to_timeout(minute: 5)

  @impl true
  def rate_limit_ms, do: to_timeout(minute: 5)

  @impl true
  def mode, do: Application.get_env(:ops_center, :placement_orphan_converger_mode, :shadow)

  @impl true
  def divergence_key(%{id: id}), do: {:placement_orphan, id}

  @impl true
  def observe do
    case SafeRead.read(Project, authorize?: false) do
      {:ok, projects} ->
        {covered, running} = observed_running()
        {:ok, %{projects: projects, covered: covered, running: running}}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, other}
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def diagnose(%{projects: projects, covered: covered, running: running}) do
    Enum.flat_map(projects, fn project ->
      case safe_plan(project) do
        nil ->
          []

        plan ->
          log_unconverged_drift(project, plan)
          orphans(project, plan, covered, running)
      end
    end)
  end

  @doc """
  Pure gate: shape `plan.remove` rows into removal divergences, keeping only those
  on a COVERED server with no backing VM, and never the project's last placement.

  `existing_count` is the project's total placement row count — the last-placement
  guard reads it so an empty composition can never wipe the set.
  """
  @spec confirm_orphans([map()], map(), MapSet.t(), %{optional(String.t()) => [String.t()]}, [
          map()
        ]) :: [map()]
  def confirm_orphans(removals, project, covered, running, existing) do
    keep_at_least_one? = length(removals) < length(existing)

    removals
    |> Enum.filter(fn row ->
      server = to_string(row.server_name)

      keep_at_least_one? and MapSet.member?(covered, server) and
        not backing_vm?(project.slug, row.name, Map.get(running, server, []))
    end)
    |> Enum.map(fn row ->
      %{
        id: row.id,
        project_id: project.id,
        project_slug: project.slug,
        server_name: to_string(row.server_name),
        name: to_string(row.name)
      }
    end)
  end

  @doc """
  True iff `vm_name` is a VM of `placement_name` for `base` (the dasherized slug),
  by the actuator's `predicted_vm_name/3` scheme.

  The `default` case is the subtle one: `example-app-<hash12>` belongs to `default`,
  but `example-app-build-<hash12>` does NOT — a bare prefix test would match both and
  make every orphan look backed, silently disabling the reaper.
  """
  @spec vm_belongs?(String.t(), String.t(), String.t()) :: boolean()
  def vm_belongs?(vm_name, base, placement_name) when placement_name in [nil, "default"] do
    case String.split(vm_name, base <> "-", parts: 2) do
      ["", rest] -> hash_only?(rest)
      _ -> false
    end
  end

  def vm_belongs?(vm_name, base, placement_name) do
    String.starts_with?(vm_name, base <> "-" <> placement_name <> "-")
  end

  @impl true
  def converge(%{id: id} = d) do
    Logger.warning(
      "PlacementOrphan: removing placement row id=#{id} project=#{d.project_slug} " <>
        "server=#{d.server_name} placement=#{d.name} — no longer in the composition, no backing VM"
    )

    case Ash.get(Placement, id, authorize?: false) do
      {:ok, row} ->
        Ash.destroy!(row, authorize?: false)
        :ok

      # Already gone (a concurrent reap, or an operator). Nothing to do.
      {:error, _} ->
        :ok
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def verify(%{id: id}) do
    case Ash.get(Placement, id, authorize?: false) do
      {:error, _} -> :ok
      {:ok, _} -> {:error, :still_present}
    end
  end

  # ---- internals ----

  defp orphans(project, plan, covered, running) do
    case Placement.for_project(project.id, authorize?: false) do
      {:ok, existing} -> confirm_orphans(plan.remove, project, covered, running, existing)
      _ -> []
    end
  end

  # A project with no composition expands to nothing; planning it would propose
  # removing every row it has. `expand/1` returning [] must never be read as "remove
  # everything" — skip those projects entirely rather than rely on the last-placement
  # guard alone.
  defp safe_plan(project) do
    case Composition.expand(project) do
      [] -> nil
      _ -> Composition.plan(project)
    end
  rescue
    _ -> nil
  end

  defp log_unconverged_drift(_project, %{create: [], update: []}), do: :ok

  defp log_unconverged_drift(project, %{create: c, update: u}) do
    Logger.info(
      "PlacementOrphan: #{project.slug} composition drift NOT converged here " <>
        "(create=#{length(c)} update=#{length(u)}) — this converger owns removals only; " <>
        "see B-696 (direction of authority) before wiring create/update"
    )
  end

  defp backing_vm?(slug, placement_name, vm_names) do
    base = String.replace(to_string(slug), "_", "-")
    Enum.any?(vm_names, &vm_belongs?(&1, base, to_string(placement_name)))
  end

  defp hash_only?(rest), do: Regex.match?(~r/^[0-9a-f]{12}$/, rest)

  defp observed_running do
    connected = MapSet.new(FuseboxNodes.connected(), fn {_node, s} -> s end)

    case RunningVms.gather() do
      %{error: nil, vms: vms} ->
        errored = vms |> Enum.filter(&Map.has_key?(&1, "error")) |> MapSet.new(& &1["server"])

        running =
          vms
          |> Enum.filter(&is_binary(&1["vm_name"]))
          |> Enum.group_by(& &1["server"], & &1["vm_name"])

        {MapSet.difference(connected, errored), running}

      _ ->
        {MapSet.new(), %{}}
    end
  rescue
    _ -> {MapSet.new(), %{}}
  end
end
