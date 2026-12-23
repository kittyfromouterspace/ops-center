defmodule OpsCenter.ControlPlane.NetworkPoolCarveLockTest do
  # B-37: every carve (backstop reconcile_all, an actuator's on-demand
  # ensure_pool_for) takes one transaction-scoped advisory lock BEFORE it reads
  # the pools, so two carvers never pick the same free block. The sandbox has a
  # single connection, so real concurrency can't be shown here; the repo's query
  # telemetry shows the lock and its order against the pool read instead.
  #
  # async: false — a global telemetry handler.
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.NetworkPoolPlanner
  alias OpsCenter.Factory

  setup do
    test_pid = self()
    handler = "b37-carve-lock-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ops_center, :repo, :query],
      fn _event, _measurements, meta, _ ->
        if self() == test_pid, do: send(test_pid, {:query, meta[:query], meta[:params]})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    project =
      Factory.create!(:project, %{
        slug: "carve-#{System.unique_integer([:positive])}",
        vm_ip: nil,
        target_servers: ["server2"]
      })

    server = Factory.create!(:server, %{name: "server2"})
    flush_queries()
    {:ok, project: project, server: server}
  end

  test "ensure_pool_for takes the carve lock before it reads the pools", %{project: p, server: s} do
    assert {:ok, {:created, _}} = NetworkPoolPlanner.ensure_pool_for(p.id, s.id)
    assert_lock_before_pool_read(collect_queries())
  end

  test "reconcile_all takes the same lock before it reads the pools" do
    assert {:ok, _} = NetworkPoolPlanner.reconcile_all(dry_run: true)
    assert_lock_before_pool_read(collect_queries())
  end

  test "a second ensure for the same pair is a no-op (idempotent)", %{project: p, server: s} do
    assert {:ok, {:created, _}} = NetworkPoolPlanner.ensure_pool_for(p.id, s.id)
    assert {:ok, {:unchanged, _}} = NetworkPoolPlanner.ensure_pool_for(p.id, s.id)
  end

  defp assert_lock_before_pool_read(queries) do
    key = NetworkPoolPlanner.carve_lock_key()

    lock_at =
      Enum.find_index(queries, fn {q, params} ->
        String.contains?(q, "pg_advisory_xact_lock") and params == [key]
      end)

    pool_read_at =
      Enum.find_index(queries, fn {q, _} ->
        String.contains?(q, "server_network_pools") and
          String.starts_with?(String.trim_leading(q), "SELECT")
      end)

    assert lock_at, "no pg_advisory_xact_lock(#{inspect(key)}) query"
    assert pool_read_at, "no read of server_network_pools"
    assert lock_at < pool_read_at, "the pools were read before the carve lock was taken"
  end

  defp collect_queries(acc \\ []) do
    receive do
      {:query, q, params} -> collect_queries([{to_string(q), params} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp flush_queries do
    receive do
      {:query, _, _} -> flush_queries()
    after
      0 -> :ok
    end
  end
end
