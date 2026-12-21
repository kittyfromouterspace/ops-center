defmodule OpsCenter.Infrastructure.DatabaseCatalog do
  @moduledoc """
  B-1: read-only questions about the Postgres cluster, asked through the
  control plane's own connection. `pg_roles` and `pg_database` are readable by
  every role, so this needs no extra grant.
  """

  alias OpsCenter.Repo

  @spec role_exists?(String.t()) :: boolean()
  def role_exists?(name) do
    match?(%{rows: [_ | _]}, Repo.query!("SELECT 1 FROM pg_roles WHERE rolname = $1", [name]))
  end

  @doc "The owner of a database, or nil when it does not exist."
  @spec database_owner(String.t()) :: String.t() | nil
  def database_owner(name) do
    case Repo.query!(
           "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = $1",
           [name]
         ) do
      %{rows: [[owner]]} -> owner
      _ -> nil
    end
  end
end
