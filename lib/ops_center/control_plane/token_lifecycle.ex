defmodule OpsCenter.ControlPlane.TokenLifecycle do
  @moduledoc """
  Heartbeat-driven boot-token auto-disable.

  Strategy ("3b" in the secrets-at-boot design): once every replica
  for a `(project, desired_version)` pair reports `health: :ok` and
  `observed_version == desired_version`, the boot token(s) issued
  for that pair are no longer needed. We disable them so a leaked
  `/run/ops/boot-token` cannot be replayed indefinitely.

  Idempotent. Skips silently if intent / replica state is incomplete
  (the next heartbeat tries again).

  See `docs/manifest.md` §1.4 (self-reported observed state) and
  the secrets-at-boot strategy notes.
  """

  alias OpsCenter.ControlPlane.Secrets
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server

  require Logger

  @doc """
  After a heartbeat is recorded for a project, check whether all
  replicas have converged on the desired version and are healthy.
  If yes, disable any active tokens for `(slug, desired_version)`.
  """
  @spec check(String.t(), Ash.UUID.t()) :: :ok
  def check(slug, project_id) when is_binary(slug) and is_binary(project_id) do
    with {:ok, intent} <- get_intent(project_id),
         {:ok, server_ids} <- resolve_replica_server_ids(intent),
         {:ok, replicas} <- list_replicas(project_id) do
      if all_converged_and_healthy?(intent, server_ids, replicas) do
        Secrets.disable_for_replica(slug, intent.desired_version)
      else
        :ok
      end
    else
      :skip ->
        :ok

      {:error, reason} ->
        Logger.debug("TokenLifecycle.check skipped slug=#{slug} reason=#{inspect(reason)}")

        :ok
    end
  end

  defp get_intent(project_id) do
    case ProjectIntent.for_project(project_id, authorize?: false, not_found_error?: false) do
      {:ok, nil} ->
        :skip

      {:ok, intent} ->
        if has_required_fields?(intent), do: {:ok, intent}, else: :skip

      {:error, _} = err ->
        err
    end
  end

  defp has_required_fields?(%{desired_version: v, replica_servers: r})
       when is_binary(v) and v != "" and is_list(r) and r != [], do: true

  defp has_required_fields?(_), do: false

  defp resolve_replica_server_ids(%{replica_servers: names}) when is_list(names) do
    case OpsCenter.Ash.SafeRead.read(Server, authorize?: false) do
      {:ok, all} ->
        by_name = Map.new(all, &{&1.name, &1.id})

        case Enum.map(names, &Map.get(by_name, &1)) do
          ids when length(ids) == length(names) ->
            case Enum.reject(ids, &is_nil/1) do
              ^ids -> {:ok, ids}
              _ -> :skip
            end

          _ ->
            :skip
        end

      {:error, _} ->
        :skip
    end
  end

  defp list_replicas(project_id) do
    ReplicaState.for_project(project_id, authorize?: false)
  end

  defp all_converged_and_healthy?(intent, expected_server_ids, replicas) do
    by_server = Map.new(replicas, &{&1.server_id, &1})

    Enum.all?(expected_server_ids, fn sid ->
      case Map.get(by_server, sid) do
        nil ->
          false

        replica ->
          replica.health == :ok and replica.observed_version == intent.desired_version
      end
    end)
  end
end
