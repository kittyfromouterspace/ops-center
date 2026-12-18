defmodule Mix.Tasks.OpsCenter.Db.BootstrapReplication do
  @shortdoc "Bootstrap MariaDB GTID replication primary -> replica (B-4732)."
  @moduledoc """
  Operator tool to wire the fleet MariaDB replication stream at first-boot
  bring-up (before any MariaDB-backed project onboards):

      mix ops_center.db.bootstrap_replication --primary compute1 --replica compute2

  Ensures the replication user on the primary, seeds the replica from a
  read-locked dump (destructive on a FRESH, unconfigured replica only —
  refuses otherwise), then CHANGE MASTER at the captured GTID position
  and verifies both replication threads run. Requires `mariadb-dump` and
  `mariadb` client binaries on the control-plane host (ship the MariaDB
  client package in the ops_center guest `.fusebox-packages`).

  The replication password is generated once and stored as the
  `system/mariadb_repl_password` secret; re-runs fails seed on an
  already-configured replica by design (use the promote/rejoin runbook
  in docs/profiles.md for topology changes after bring-up).
  """

  use Mix.Task

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.DatabaseProvisioner

  require Ash.Query

  @impl Mix.Task
  def run(argv) do
    {opts, _args, _} = OptionParser.parse(argv, strict: [primary: :string, replica: :string])
    Mix.Task.run("app.start")

    primary = Keyword.get(opts, :primary)
    replica = Keyword.get(opts, :replica)

    if !primary || !replica do
      Mix.shell().error("usage: mix ops_center.db.bootstrap_replication --primary <name> --replica <name>")

      exit({:shutdown, 1})
    end

    password = repl_password()

    case DatabaseProvisioner.bootstrap_replication(replica, primary, password) do
      {:ok, %{gtid_pos: pos}} ->
        Mix.shell().info("""
        MariaDB replication bootstrapped: #{primary} (primary) -> #{replica} (replica) at GTID #{pos}.
        Verify with SHOW SLAVE STATUS on #{replica}; guests keep dialing their local :3306 frontend.
        """)

      {:error, reason} ->
        Mix.shell().error("bootstrap failed: #{inspect(reason)}")
        exit({:shutdown, 1})
    end
  end

  defp repl_password do
    case Secret
         |> Ash.Query.filter(service == "system" and key == "mariadb_repl_password")
         |> Ash.read_one(authorize?: false) do
      {:ok, %{value: pw}} when is_binary(pw) and pw != "" ->
        pw

      _ ->
        pw = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

        :ok =
          Secret.set_secret(
            "system",
            "mariadb_repl_password",
            pw,
            "MariaDB replication user password",
            authorize?: false
          )

        pw
    end
  end
end
