defmodule OpsCenter.Environments.RefreshDb do
  @moduledoc """
  B-5264: the database primitives a refresh of test from live needs. The
  MariaDB implementation is `OpsCenter.Infrastructure.MariaDBRefresh`, the
  Postgres one `OpsCenter.Infrastructure.PostgresRefresh` (B-5302); tests
  use a fake, so the refresh's order, refusals and cleanup are checked
  without a server.

  Every function takes a data-host name (a MariaDB host as in
  `MariaDBAdmin.hosts/0`, or the Patroni leader's host) and validated
  database identifiers.
  """

  @doc "The SQL dialect `Anonymise.Sql` and `Anonymise.Verify` write for this driver (B-5302)."
  @callback dialect() :: :mysql | :postgres

  @doc "Where to dump live from: a replica when there is one, else its home host."
  @callback source_server(live :: map()) :: {:ok, String.t()} | {:error, term()}

  @doc "The data host a project's database lives on."
  @callback home_server(project :: map()) :: {:ok, String.t()} | {:error, term()}

  @doc "Views, routines, triggers and events in the database, by name (the first version refuses them)."
  @callback unsupported_objects(server :: String.t(), db :: String.t()) ::
              {:ok, [String.t()]} | {:error, term()}

  @doc "A consistent dump of one database into `path` (0600)."
  @callback dump(server :: String.t(), db :: String.t(), path :: Path.t()) ::
              :ok | {:error, term()}

  @doc "An empty database no app user can reach."
  @callback create_database(server :: String.t(), name :: String.t()) :: :ok | {:error, term()}

  @doc "Load the dump at `path` into `db`."
  @callback load(server :: String.t(), db :: String.t(), path :: Path.t()) ::
              :ok | {:error, term()}

  @doc "The columns of `db` with type, nullability and maximum length."
  @callback columns(server :: String.t(), db :: String.t()) :: {:ok, [map()]} | {:error, term()}

  @doc "Set `@anon_key` to `key`, run the truncates, then the updates in one transaction."
  @callback apply(server :: String.t(), db :: String.t(), key :: String.t(), plan :: map()) ::
              :ok | {:error, term()}

  @doc "Run each count query; `[%{label, n}]`."
  @callback counts(server :: String.t(), db :: String.t(), queries :: [map()]) ::
              {:ok, [%{label: String.t(), n: non_neg_integer()}]} | {:error, term()}

  @doc """
  Replace target's data with scratch's, keeping target's under `old`:
  MariaDB moves the tables in one RENAME TABLE, Postgres renames the
  databases (B-5302).
  """
  @callback swap(
              server :: String.t(),
              target :: String.t(),
              scratch :: String.t(),
              old :: String.t()
            ) ::
              :ok | {:error, term()}

  @doc "Drop a database (never a user)."
  @callback drop(server :: String.t(), name :: String.t()) :: :ok | {:error, term()}
end
