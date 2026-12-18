defmodule OpsCenter.ControlPlane.PlacementBackfill do
  @moduledoc """
  One-shot, idempotent backfill that materialises a `Placement` (B-401) for
  every existing `(project, server)` replica, mirroring the project's current
  role (`APP_ROLE` from `config`, see `RoleEnv`), VM resources, and version pin.

  INERT: nothing reads placements until B-402 (EnvBuilder) / B-395 (actuator) /
  B-396 (reconciler) switch the consumers over. This only populates the new
  table from the live fleet shape, so those increments have data and the model
  is exercised against reality. Re-runnable (upsert on `(project, server,
  name)`). Run after the migration:

      OpsCenter.ControlPlane.PlacementBackfill.run()

  For example_app today this yields placements UNDER EACH CURRENT PROJECT
  (example_app→web@several hosts, example_app_ingest→ingest@a compute host, …); the cutover to
  one Project owning all five (B-397) re-parents them.
  """
  alias OpsCenter.ControlPlane.RoleEnv
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent

  @spec run() :: [Placement.t()]
  def run do
    [authorize?: false]
    |> Project.list!()
    |> Enum.flat_map(&backfill_project/1)
  end

  defp backfill_project(project) do
    intent = fetch_intent(project.id)
    role = RoleEnv.role_from_config(project.config)
    name = role || "default"

    intent
    |> replica_servers(project)
    |> Enum.map(fn server ->
      Placement.upsert!(
        %{
          project_id: project.id,
          server_name: server,
          name: name,
          role: role,
          cpu_units: project.cpu_units,
          memory_mb: project.memory_mb,
          disk_size_mb: project.disk_size_mb,
          sidecar_path: project.sidecar_path,
          version_pinned: pinned?(intent)
        },
        authorize?: false
      )
    end)
  end

  # ProjectIntent.for_project is a get? read (≤1 intent per project), so it
  # returns the struct or nil — not a list.
  defp fetch_intent(project_id) do
    case ProjectIntent.for_project(project_id, authorize?: false) do
      {:ok, intent} -> intent
      _ -> nil
    end
  end

  defp replica_servers(nil, project), do: project.target_servers || []

  defp replica_servers(intent, project), do: intent.replica_servers || project.target_servers || []

  defp pinned?(nil), do: false
  defp pinned?(intent), do: intent.version_pinned || false
end
