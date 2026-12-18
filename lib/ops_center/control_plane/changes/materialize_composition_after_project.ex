defmodule OpsCenter.ControlPlane.Changes.MaterializeCompositionAfterProject do
  @moduledoc """
  Ash `after_action` change: materialize `Placement` rows from a composed
  project's `composition` the moment the composition (or its activation flag)
  changes, via `Composition.apply_plan/2` — the designated single writer for
  the desired placement set (manifest §4 inv 1: "operator / composition
  expander"), covering create, update AND remove.

  Why this exists: `Placements.resources/3` — the actuator's sizing/pinning
  source — reads the materialized ROW, not the composition. A composition
  edit therefore changed the FleetIntent identity immediately but left every
  VM's resources stale until someone hand-ran `Composition.apply_plan/1`
  (2026-10-10: the example_app compute resize 32→52 GB recreated twice at the
  old size before the manual RPC). The composition is the document an
  operator edits; the row is what the fleet reads — this change keeps them
  in lockstep instead of relying on an unwritten runbook step.

  Gated on `Composition.materialization_enabled?/1` so the staging workflow
  keeps its contract: a composition can be authored and observed on /drift
  WITHOUT co-locating VMs, then activated by `config["placement_materialization"]`
  — and that activation flip itself triggers materialization here.

  Runs post-commit; errors are logged, never raised — a project mutation must
  not roll back (or 500) because placement materialization glitched. The next
  composition/config write (or an explicit `apply_plan/1`) retries.
  """

  use Ash.Resource.Change

  alias OpsCenter.ControlPlane.Composition

  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    if materialize?(changeset) do
      Ash.Changeset.after_action(changeset, fn _changeset, project ->
        case safe_apply(project) do
          {:ok, %{created: c, updated: u, removed: r}} when c + u + r > 0 ->
            Logger.info(
              "MaterializeCompositionAfterProject: #{project.slug} placements " <>
                "created=#{c} updated=#{u} removed=#{r}"
            )

          {:ok, _no_change} ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "MaterializeCompositionAfterProject: apply_plan failed for #{project.slug}: #{inspect(reason)}"
            )
        end

        {:ok, project}
      end)
    else
      changeset
    end
  end

  # Fire when the composition itself changed, or when THIS write flips
  # materialization on — both under the post-write state of the activation
  # flag (never materialize a composition the operator is still staging).
  defp materialize?(changeset) do
    enabled?(config_after(changeset)) and
      (Ash.Changeset.changing_attribute?(changeset, :composition) or
         flipped_on?(changeset))
  end

  defp flipped_on?(changeset) do
    Ash.Changeset.changing_attribute?(changeset, :config) and
      not enabled?(changeset.data.config)
  end

  defp config_after(changeset) do
    case Ash.Changeset.fetch_change(changeset, :config) do
      {:ok, config} -> config
      :error -> changeset.data.config
    end
  end

  defp enabled?(config), do: Composition.materialization_enabled?(%{config: config || %{}})

  defp safe_apply(project) do
    {:ok, Composition.apply_plan(project)}
  rescue
    e -> {:error, Exception.message(e)}
  end
end
