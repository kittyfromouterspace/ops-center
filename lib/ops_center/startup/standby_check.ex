defmodule OpsCenter.Startup.StandbyCheck do
  @moduledoc """
  Detects whether the local Postgres is a standby (read-only replica).

  Used at boot to decide whether Oban can start with peer election enabled.
  A standby cannot create temporary/unlogged tables, which Oban.Peer
  requires for distributed leader election. Skipping peer on standby nodes
  prevents crash-loops after Patroni failover.
  """

  require Logger

  @doc "Returns true if the local Postgres is a standby (pg_is_in_recovery() = true)."
  def standby? do
    case run_check() do
      {:ok, true} ->
        Logger.info("StandbyCheck: Postgres is a standby — Oban will start without peer")
        true

      {:ok, false} ->
        Logger.info("StandbyCheck: Postgres is primary")
        false

      {:error, reason} ->
        Logger.warning("StandbyCheck: could not determine recovery state: #{inspect(reason)} — assuming primary")

        false
    end
  end

  defp run_check do
    "SELECT pg_is_in_recovery()"
    |> OpsCenter.Repo.query!([])
    |> Map.get(:rows)
    |> case do
      [[true]] -> {:ok, true}
      [[false]] -> {:ok, false}
      other -> {:error, {:unexpected_result, other}}
    end
  rescue
    e -> {:error, e}
  end
end
