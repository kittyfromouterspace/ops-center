defmodule OpsCenter.Startup.MigrationRunner do
  @moduledoc """
  Runs Ecto migrations on application startup, before the app accepts traffic.

  Placed in the supervision tree after Repo but before Oban and the web endpoint.
  Ecto's built-in advisory lock prevents parallel migration from multiple nodes.
  """

  use GenServer

  require Logger

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    run_migrations()
    :ignore
  end

  defp run_migrations do
    repos = Application.fetch_env!(:ops_center, :ecto_repos)

    for repo <- repos do
      Logger.info("Running migrations for #{inspect(repo)}")

      # Ecto.Migrator acquires an advisory lock to prevent parallel migration.
      case bounded_run(repo) do
        [] ->
          Logger.info("No pending migrations for #{inspect(repo)}")

        migrations when is_list(migrations) ->
          Logger.info("Applied #{length(migrations)} migration(s) for #{inspect(repo)}")
      end
    end
  rescue
    e in Postgrex.Error ->
      # B-051 follow-up (2026-06-02): on a read-only standby (25006),
      # the MigrationRunner must not crash the app. The primary node
      # already ran the migrations. Silently skip.
      if e.postgres.code == :read_only_sql_transaction do
        Logger.info("MigrationRunner: skipping — database is read-only (standby)")
      else
        reraise e, __STACKTRACE__
      end

    e in DBConnection.ConnectionError ->
      Logger.warning("MigrationRunner: database connection error (#{Exception.message(e)}), skipping")
  end

  # B-733/B-757: bound the migration the same way `Release.migrate` is bounded.
  #
  # This is a SECOND migration path and it was missed when Release.migrate was
  # fixed — it runs in the supervision tree on every boot, on the app's OWN
  # Repo pool, which makes it the more dangerous of the two: a migration stuck
  # here holds a connection from the very pool that was exhausted on
  # 2026-07-26.
  #
  # B-1037 (2026-08-09): the previous implementation pinned one connection with
  # `repo.checkout/1` and issued session `SET`s on it. That pins the connection
  # on the ECTO side only — it says nothing about which backend PgBouncer lands
  # each statement on, and prod runs `pool_mode = transaction`. Each standalone
  # `SET` committed as its own transaction and was handed back to the pool, so
  # the migration's `LOCK TABLE schema_migrations` could run on a backend that
  # never saw the bound. It did: an abandoned holder sat `idle in transaction`
  # for 519 s with 35 waiters behind it, starving the shared pool and blinding
  # fleet heartbeats.
  #
  # So this path now does what `Release.migrate` does — `Ecto.Migrator.with_repo`
  # over a DIRECT (non-pooler) session URL, via the shared
  # `OpsCenter.Release.migration_connect_opts/0`. That fixes both halves at once:
  # the bounds actually bind, AND the migration no longer borrows a connection
  # from the live app pool it was capable of exhausting.
  defp bounded_run(repo) do
    {:ok, result, _} =
      Ecto.Migrator.with_repo(
        repo,
        &Ecto.Migrator.run(&1, :up, all: true),
        OpsCenter.Release.migration_connect_opts()
      )

    result
  end
end
