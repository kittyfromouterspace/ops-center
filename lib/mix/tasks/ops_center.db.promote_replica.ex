defmodule Mix.Tasks.OpsCenter.Db.PromoteReplica do
  @shortdoc "Promote a MariaDB replica to primary (B-4732 runbook)."
  @moduledoc """
  Operator failover tool: promote a MariaDB replica to primary
  (STOP SLAVE + RESET SLAVE ALL):

      mix ops_center.db.promote_replica --server compute2

  FENCE THE OLD PRIMARY FIRST (stop its container / isolate it): accepting
  writes on both sides forks GTID history, and the old primary then needs
  errant-GTID reconciliation before it can rejoin as a replica — see
  docs/profiles.md "Dataplane replication + failover proofs". After
  promotion, the HAProxy frontend follows via the configured host (the
  replica host's frontend already routes to its local container).
  """

  use Mix.Task

  alias OpsCenter.Infrastructure.MariaDBAdmin

  @impl Mix.Task
  def run(argv) do
    {opts, args, _} = OptionParser.parse(argv, strict: [server: :string])
    Mix.Task.run("app.start")

    server = Keyword.get(opts, :server) || List.first(args)

    if !server do
      Mix.shell().error("usage: mix ops_center.db.promote_replica --server <name>")
      exit({:shutdown, 1})
    end

    case MariaDBAdmin.promote_replica(server) do
      :ok ->
        Mix.shell().info(
          "Promoted #{server} to MariaDB primary (replication config reset). " <>
            "Confirm the old primary is fenced and cannot accept writes."
        )

      {:error, reason} ->
        Mix.shell().error("promote failed: #{inspect(reason)}")
        exit({:shutdown, 1})
    end
  end
end
