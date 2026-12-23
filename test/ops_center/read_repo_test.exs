defmodule OpsCenter.ReadRepoTest do
  @moduledoc """
  B-5196: lag-tolerant reads go to the Postgres read replica
  (`OpsCenter.ReplicaRepo`, from `REPLICA_DATABASE_URL`) when it runs, to
  `OpsCenter.Repo` otherwise, and back to `Repo` when the replica cannot be
  reached.

  Not async: a running `ReplicaRepo` is a named process, and async tests that
  read through `ReadRepo` inside the sandbox must not see it.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ReadRepo
  alias OpsCenter.ReplicaRepo
  alias OpsCenter.Repo

  @lib Path.expand("../../lib/ops_center", __DIR__)

  defp attach(events) do
    ref = make_ref()
    test = self()
    id = "read-repo-#{inspect(ref)}"
    :telemetry.attach_many(id, events, fn ev, m, md, _ -> send(test, {:ev, ev, m, md}) end, nil)
    on_exit(fn -> :telemetry.detach(id) end)
  end

  # The test database's own settings, outside the sandbox: a stand-in replica.
  defp replica_opts(overrides) do
    Repo.config()
    |> Keyword.take([:username, :password, :hostname, :port, :database, :types])
    |> Keyword.put(:pool_size, 1)
    |> Keyword.merge(overrides)
  end

  describe "without a replica" do
    test "reads go to Repo" do
      refute ReplicaRepo.running?()
      assert ReadRepo.repo() == Repo
      attach([[:ops_center, :read_repo, :query]])

      assert %{rows: [[1]]} = ReadRepo.query!("SELECT 1", [])
      assert_receive {:ev, [:ops_center, :read_repo, :query], %{count: 1}, %{repo: :primary}}
    end
  end

  describe "with a running replica" do
    test "reads go to the replica" do
      import Ecto.Query

      start_supervised!({ReplicaRepo, replica_opts([])})
      assert ReplicaRepo.running?()
      assert ReadRepo.repo() == ReplicaRepo
      attach([[:ops_center, :read_repo, :query]])

      assert %{rows: [[2]]} = ReadRepo.query!("SELECT 2", [])
      assert_receive {:ev, [:ops_center, :read_repo, :query], %{count: 1}, %{repo: :replica}}

      assert ReadRepo.one(from(x in fragment("SELECT 3 AS v"), select: x.v)) == 3
      assert ReadRepo.all(from(x in fragment("SELECT 4 AS v"), select: x.v)) == [4]
    end

    @tag capture_log: true
    test "an unreachable replica falls back to Repo" do
      start_supervised!(
        {ReplicaRepo,
         replica_opts(
           hostname: "127.0.0.1",
           # Nothing listens on port 1: every checkout fails fast.
           port: 1,
           queue_target: 10,
           queue_interval: 50,
           backoff_min: 1_000
         )}
      )

      attach([[:ops_center, :read_repo, :query], [:ops_center, :read_repo, :fallback]])

      assert %{rows: [[5]]} = ReadRepo.query!("SELECT 5", [])
      assert_receive {:ev, [:ops_center, :read_repo, :fallback], %{count: 1}, %{reason: _}}
      assert_receive {:ev, [:ops_center, :read_repo, :query], %{count: 1}, %{repo: :primary}}
    end

    test "a query error is raised, not retried on Repo" do
      start_supervised!({ReplicaRepo, replica_opts([])})
      attach([[:ops_center, :read_repo, :fallback]])

      assert_raise Postgrex.Error, fn ->
        ReadRepo.query!("SELECT * FROM no_such_table_b5196", [])
      end

      refute_received {:ev, [:ops_center, :read_repo, :fallback], _, _}
    end
  end

  test "ReplicaRepo is read-only: it has no write functions" do
    Code.ensure_loaded!(ReplicaRepo)

    for {fun, arity} <- [
          insert: 2,
          update: 2,
          delete: 2,
          insert_all: 3,
          update_all: 3,
          delete_all: 2
        ] do
      refute function_exported?(ReplicaRepo, fun, arity), "ReplicaRepo.#{fun}/#{arity} exists"
    end
  end

  test "ReplicaRepo sessions are read-only on the server too" do
    # The proxy also routes to the leader (its /read-only check passes there),
    # so raw SQL must not be able to write through it.
    start_supervised!({ReplicaRepo, replica_opts(ReplicaRepo.session_opts())})

    assert {:error, %Postgrex.Error{postgres: %{code: :read_only_sql_transaction}}} =
             ReplicaRepo.query("CREATE TABLE b5196_must_not_exist (id int)")
  end

  test "the application starts ReplicaRepo only when it is configured" do
    prev = Application.get_env(:ops_center, ReplicaRepo)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, ReplicaRepo, prev),
        else: Application.delete_env(:ops_center, ReplicaRepo)
    end)

    Application.delete_env(:ops_center, ReplicaRepo)
    assert OpsCenter.Application.replica_repo_child() == []

    Application.put_env(:ops_center, ReplicaRepo, url: "ecto://u:p@replica.invalid:6433/db")
    assert OpsCenter.Application.replica_repo_child() == [ReplicaRepo]
  end

  test "ReplicaRepo is not a migration repo" do
    refute ReplicaRepo in Application.get_env(:ops_center, :ecto_repos, [])
  end

  test "the change-failure report and the step statistics read through ReadRepo" do
    cf = File.read!(Path.join(@lib, "change_failure.ex"))
    refute cf =~ ~r/(?<!Read)Repo\.query!/, "change_failure.ex still queries Repo directly"
    assert cf =~ "ReadRepo.query!"

    st = File.read!(Path.join(@lib, "step_timings.ex"))
    assert st =~ "ReadRepo.query!(@step_stats_sql"
    assert st =~ "ReadRepo.query!(@gap_stats_sql"
  end
end
