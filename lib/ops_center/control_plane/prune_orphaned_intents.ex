defmodule OpsCenter.ControlPlane.PruneOrphanedIntents do
  @moduledoc """
  Remove decommissioned server names from `ProjectIntent.replica_servers` lists.

  An "orphaned" replica server is one that doesn't have a row in the
  `Servers` table. Cleaning it up makes the `/drift` dashboard stop
  rendering rows that can never converge — we can't post heartbeats for
  a server that doesn't exist.

  Behavior per intent:
    * Drop any orphaned entries from `replica_servers`.
    * If the cleaned list becomes empty, **pause the intent** (we never
      delete; if the project comes back, the operator can resume).
    * Otherwise, update `replica_servers` to the cleaned list.

  See `docs/future-architecture.md`.
  """

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.Server

  require Logger

  @type opts :: [dry_run: boolean()]
  @type summary :: %{
          intents_examined: non_neg_integer(),
          intents_pruned: non_neg_integer(),
          intents_paused: non_neg_integer(),
          replica_entries_dropped: non_neg_integer(),
          dry_run: boolean()
        }

  @spec run(opts) :: {:ok, summary} | {:error, term()}
  def run(opts \\ []) do
    dry_run = Keyword.get(opts, :dry_run, false)

    with {:ok, servers} <- SafeRead.read(Server, authorize?: false),
         {:ok, intents} <- SafeRead.read(ProjectIntent, authorize?: false) do
      valid_names = MapSet.new(servers, & &1.name)

      summary =
        Enum.reduce(intents, init_summary(dry_run), fn intent, acc ->
          process(intent, valid_names, dry_run, acc)
        end)

      Logger.info("control_plane.prune_orphaned_intents #{inspect(summary)}")
      {:ok, summary}
    else
      {:error, reason} = err ->
        Logger.warning("control_plane.prune_orphaned_intents skipped: #{inspect(reason)}")
        err
    end
  end

  defp process(intent, valid_names, dry_run, acc) do
    current = intent.replica_servers || []
    cleaned = Enum.filter(current, &MapSet.member?(valid_names, &1))
    dropped = current -- cleaned

    cond do
      dropped == [] ->
        %{acc | intents_examined: acc.intents_examined + 1}

      cleaned == [] ->
        log_action(dry_run, "pause intent", intent, dropped: dropped)

        if !dry_run do
          intent
          |> Ash.Changeset.for_update(:update, %{
            replica_servers: [],
            paused: true
          })
          |> Ash.update!(authorize?: false)
        end

        %{
          acc
          | intents_examined: acc.intents_examined + 1,
            intents_paused: acc.intents_paused + 1,
            replica_entries_dropped: acc.replica_entries_dropped + length(dropped)
        }

      true ->
        log_action(dry_run, "prune replica_servers", intent, dropped: dropped, kept: cleaned)

        if !dry_run do
          intent
          |> Ash.Changeset.for_update(:update, %{replica_servers: cleaned})
          |> Ash.update!(authorize?: false)
        end

        %{
          acc
          | intents_examined: acc.intents_examined + 1,
            intents_pruned: acc.intents_pruned + 1,
            replica_entries_dropped: acc.replica_entries_dropped + length(dropped)
        }
    end
  end

  defp log_action(dry_run, action, intent, fields) do
    prefix = if dry_run, do: "[dry] would ", else: ""

    Logger.info("#{prefix}#{action} project_id=#{intent.project_id} #{inspect(fields)}")
  end

  defp init_summary(dry_run) do
    %{
      intents_examined: 0,
      intents_pruned: 0,
      intents_paused: 0,
      replica_entries_dropped: 0,
      dry_run: dry_run
    }
  end
end
