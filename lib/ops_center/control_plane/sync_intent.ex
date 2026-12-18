defmodule OpsCenter.ControlPlane.SyncIntent do
  @moduledoc """
  Keep `ProjectIntent.desired_config_hash` in sync with reality.

  Called from Ash `after_action` change modules on `Project`, `Secret`,
  and `ContainerBinding` mutations. The contract is:

    > After any committed change that could affect a project's rendered
    > env, its `ProjectIntent.desired_config_hash` reflects the change.

  Important: this module does **not create** intent rows. Intents are
  created explicitly by the backfill task (today) or by the GitHub
  webhook (in the future declarative model). If no intent exists for
  a project, the sync is a silent no-op — there's nothing to keep in
  sync yet.

  Failures are logged but never raised. The triggering action (a secret
  rotation, a project update) must not be aborted just because the
  control-plane sync hit a transient error; the next backfill or the
  next mutation will heal the divergence.
  """

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.ConfigHash
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent

  require Ash.Query
  require Logger

  @doc """
  Recompute and upsert the intent hash for a single project (by id).
  Reloads the project to pick up any updates already committed in the
  caller's transaction.
  """
  def sync_for_project(project_id) when is_binary(project_id) do
    case Ash.get(Project, project_id, authorize?: false) do
      {:ok, project} -> do_sync(project)
      {:error, reason} -> log_warn("project lookup failed", project_id, reason)
    end
  end

  @doc """
  Recompute the intent hash for every project that has at least one
  active `ContainerBinding` referencing the given secret.
  """
  def sync_for_secret(service, key) when is_binary(service) and is_binary(key) do
    query =
      Ash.Query.filter(
        ContainerBinding,
        secret_service == ^service and secret_key == ^key and is_active == true
      )

    case SafeRead.read(query, authorize?: false) do
      {:ok, bindings} ->
        bindings
        |> Enum.map(& &1.project_id)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.each(&sync_for_project/1)

      {:error, reason} ->
        log_warn("sync_for_secret", "#{service}/#{key}", reason)
    end
  end

  defp do_sync(project) do
    case fetch_intent(project.id) do
      nil ->
        :no_intent

      intent ->
        with {:ok, hash} <- ConfigHash.compute(project) do
          changes =
            %{}
            |> put_if_changed(:desired_config_hash, intent.desired_config_hash, hash)
            |> put_if_changed(
              :replica_servers,
              intent.replica_servers,
              replica_servers_for(project, intent)
            )

          if changes == %{} do
            :unchanged
          else
            intent
            |> Ash.Changeset.for_update(:update, changes, authorize?: false)
            |> Ash.update()
            |> case do
              {:ok, _} ->
                Logger.debug(
                  "control_plane.sync_intent project=#{project.slug} changes=#{inspect(Map.keys(changes))} hash=#{String.slice(hash, 0, 12)}"
                )

                # B-175: do NOT eagerly push the env file here. `Fusebox.HeartbeatPump`
                # derives `observed_config_hash` from the on-disk `/etc/firecracker/<slug>.env`
                # (manifest §2.8). Rewriting that file the instant `desired_config_hash`
                # changes makes the next pump tick report the NEW hash as *observed* while
                # the running VM still holds its boot-time env — the reconciler then sees
                # `observed == desired` → `:converged` and `apply_config` never fires
                # (blog several hosts silently kept the 2-node CLUSTER_NODES env for 27 h on
                # 2026-06-12). The env file is now written ONLY by the apply path, which
                # also restarts the VM: the actuator passes fresh `env_content` to
                # `Fusebox.ControlPlane.DefaultAdapter.write_env/2` on both `apply_version`
                # and `apply_config` (config_opts/start_opts), so on-disk env regen is
                # already covered — and the file (hence `observed_config_hash`) flips only
                # when the VM is actually (re)started, never on a bare mutation. This makes
                # the apply path the single writer of the per-server env file (manifest
                # §4 inv. 1) and the on-disk hash a faithful observed signal. Operators can
                # still force a render via `mix ops_center.control_plane.regen_env`.

                :updated

              {:error, reason} ->
                log_warn("intent update failed", project.slug, reason)
            end
          end
        end
    end
  end

  # B-172 #2: keep `intent.replica_servers` in sync with the project's
  # `target_servers`. Before this, replica_servers was written only by the
  # webhook upsert — so an operator adding a server to `target_servers` had
  # to also hand-edit the intent, or the reconciler never evaluated the new
  # (project, server) pair at all. An empty/nil `target_servers` keeps the
  # intent's current value: we never want a partial project edit to wipe
  # the placement list and orphan running replicas.
  defp replica_servers_for(%{target_servers: targets}, _intent) when is_list(targets) and targets != [], do: targets

  defp replica_servers_for(_project, intent), do: intent.replica_servers

  defp put_if_changed(changes, _key, current, current), do: changes
  defp put_if_changed(changes, key, _current, new), do: Map.put(changes, key, new)

  defp fetch_intent(project_id) do
    query = Ash.Query.filter(ProjectIntent, project_id == ^project_id)

    case SafeRead.read_one(query, authorize?: false) do
      {:ok, intent} -> intent
      _ -> nil
    end
  end

  defp log_warn(label, ref, reason) do
    Logger.warning("control_plane.sync_intent #{label} ref=#{inspect(ref)} reason=#{inspect(reason)}")
  end
end
