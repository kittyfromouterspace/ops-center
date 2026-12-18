defmodule OpsCenter.Agent.Memory.Checkpoint do
  @moduledoc """
  DB-backed `Recollect.Learner.Checkpoint`: per-user-per-machine
  incremental-harvest cursors over `OpsCenter.Agent.MemoryCheckpoint`.

  `node_id/0` identifies this machine+user; `since_map/1` produces the `:since`
  filter `Recollect.Learner.CodingAgent.fetch_authorized_events/2` expects; and
  `record/3` advances the cursors after a successful harvest so the next run only
  picks up newer sessions. (The DB-less sibling for laptops without DB access is
  `Recollect.Learner.Checkpoint.File`.)
  """

  @behaviour Recollect.Learner.Checkpoint

  alias OpsCenter.Agent.MemoryCheckpoint
  alias Recollect.Learner.Checkpoint, as: HarvestCheckpoint

  @doc """
  Stable identity for this machine + OS user, e.g. `"dev@laptop"`.

  Checkpoints are scoped to this so one laptop advancing its cursor never hides
  another laptop's unimported sessions.
  """
  defdelegate node_id, to: HarvestCheckpoint

  @doc """
  Build the `:since` map for `fetch_authorized_events/2` from this node's stored
  cursors: `%{agent_string => %{project_key => iso8601}}`.
  """
  def since_map(node_id \\ node_id()) do
    case MemoryCheckpoint.for_node(node_id, authorize?: false) do
      {:ok, rows} ->
        Enum.reduce(rows, %{}, fn row, acc ->
          ts = DateTime.to_iso8601(row.last_event_at)
          agent_map = Map.get(acc, row.agent, %{})
          Map.put(acc, row.agent, Map.put(agent_map, row.project_key, ts))
        end)

      _ ->
        %{}
    end
  end

  @doc """
  Advance cursors for the harvested `mapping` (`%{agent => [project_key]}`) to
  `timestamp` for this node. Call after a successful store run.
  """
  def record(node_id \\ node_id(), mapping, timestamp) when is_map(mapping) do
    for {agent, keys} <- mapping, key <- keys do
      MemoryCheckpoint.upsert(node_id, to_string(agent), to_string(key), timestamp, authorize?: false)
    end

    :ok
  end
end
