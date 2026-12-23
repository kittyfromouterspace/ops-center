defmodule OpsCenter.ReplicaRepo do
  @moduledoc """
  B-5196: read-only connection to the Postgres read replica.

  The platform's `pg-replica-proxy` (B-596, `:6433` on each VM host's bridge)
  forwards to a Patroni member that passes `/read-only` within the lag bound.
  EnvBuilder gives Ops Center its address as `REPLICA_DATABASE_URL` when the
  ops_center project has `enable_read_replica`. Without it this repo is neither
  configured nor started.

  Use it only through `OpsCenter.ReadRepo`, which falls back to
  `OpsCenter.Repo` when this repo is not running or cannot connect.

  Read-only twice: Ecto's `read_only: true` removes the write functions, and
  every session sets `default_transaction_read_only`, because the proxy can
  also route to the leader and raw SQL would otherwise be able to write.
  It has no migrations and is not in `ecto_repos`.
  """
  use Ecto.Repo,
    otp_app: :ops_center,
    adapter: Ecto.Adapters.Postgres,
    read_only: true

  @doc "Connection options every replica session carries (merged in `init/2`)."
  @spec session_opts() :: keyword()
  def session_opts, do: [parameters: [default_transaction_read_only: "on"]]

  @impl true
  def init(_context, config) do
    params = Keyword.merge(Keyword.get(config, :parameters, []), session_opts()[:parameters])
    {:ok, Keyword.put(config, :parameters, params)}
  end

  @doc "True when runtime config gives this repo a database to connect to."
  @spec configured?() :: boolean()
  def configured? do
    config = Application.get_env(:ops_center, __MODULE__, [])
    Keyword.has_key?(config, :url) or Keyword.has_key?(config, :hostname)
  end

  @doc "True when the repo process is up."
  @spec running?() :: boolean()
  def running?, do: is_pid(Process.whereis(__MODULE__))
end
