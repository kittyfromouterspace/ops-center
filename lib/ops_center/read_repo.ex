defmodule OpsCenter.ReadRepo do
  @moduledoc """
  B-5196: the one entry point for lag-tolerant reads that may use the read
  replica.

  Reads go to `OpsCenter.ReplicaRepo` when it runs and to `OpsCenter.Repo`
  otherwise. When the replica cannot be reached (a `DBConnection.ConnectionError`,
  for example the proxy has no healthy member), the same read runs on `Repo`
  and a fallback event is emitted. A query error is raised as it is: the
  replica holds the same schema, so retrying would only repeat it.

  Only for reads that tolerate replication lag (the proxy drops a replica past
  `pg_replica_proxy_max_lag`) and never feed a write: reports and statistics.
  Never the reconciler, intents, claims or read-then-write paths.

  Telemetry:
    * `[:ops_center, :read_repo, :query]`, `%{count: 1}`, `%{repo: :replica | :primary}`
    * `[:ops_center, :read_repo, :fallback]`, `%{count: 1}`, `%{reason: term}`
  """

  alias OpsCenter.ReplicaRepo
  alias OpsCenter.Repo

  require Logger

  @doc "The repo the next read uses: the replica when it runs, else `Repo`."
  @spec repo() :: module()
  def repo, do: if(ReplicaRepo.running?(), do: ReplicaRepo, else: Repo)

  @doc "Raw SQL read, like `Repo.query!/3`."
  def query!(sql, params \\ [], opts \\ []), do: read(fn repo -> repo.query!(sql, params, opts) end)

  @doc "Like `Repo.all/2`."
  def all(queryable, opts \\ []), do: read(fn repo -> repo.all(queryable, opts) end)

  @doc "Like `Repo.one/2`."
  def one(queryable, opts \\ []), do: read(fn repo -> repo.one(queryable, opts) end)

  defp read(fun) do
    case repo() do
      ReplicaRepo ->
        try do
          result = fun.(ReplicaRepo)
          emit(:replica)
          result
        rescue
          e in DBConnection.ConnectionError ->
            :telemetry.execute([:ops_center, :read_repo, :fallback], %{count: 1}, %{
              reason: e.message
            })

            Logger.warning("ReadRepo: replica unreachable, reading from the primary: #{e.message}")

            primary(fun)
        end

      Repo ->
        primary(fun)
    end
  end

  defp primary(fun) do
    result = fun.(Repo)
    emit(:primary)
    result
  end

  defp emit(repo), do: :telemetry.execute([:ops_center, :read_repo, :query], %{count: 1}, %{repo: repo})
end
