defmodule OpsCenter.Test.StubDatabaseCatalog do
  @moduledoc """
  B-1: a stand-in for `OpsCenter.Infrastructure.DatabaseCatalog`. CREATE
  DATABASE cannot run inside the test sandbox's transaction, so tests declare
  what the cluster "has" in the calling process instead.
  """

  @doc "Declare the roles and `%{database => owner}` the catalog reports."
  def put(roles, databases), do: Process.put(__MODULE__, {MapSet.new(roles), databases})

  def role_exists?(name), do: name in elem(state(), 0)
  def database_owner(name), do: Map.get(elem(state(), 1), name)

  defp state, do: Process.get(__MODULE__, {MapSet.new(), %{}})
end
