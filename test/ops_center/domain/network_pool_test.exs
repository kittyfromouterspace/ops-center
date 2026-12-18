defmodule OpsCenter.Domain.NetworkPoolTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Domain.NetworkPool

  describe "pool_candidates/2" do
    test "lists base_ip + 1 .. base_ip + pool_size" do
      assert NetworkPool.pool_candidates("172.20.1.8", 6) == [
               "172.20.1.9",
               "172.20.1.10",
               "172.20.1.11",
               "172.20.1.12",
               "172.20.1.13",
               "172.20.1.14"
             ]
    end

    test "carries across the last octet" do
      assert NetworkPool.pool_candidates("172.20.1.254", 4) == [
               "172.20.1.255",
               "172.20.2.0",
               "172.20.2.1",
               "172.20.2.2"
             ]
    end
  end

  describe "derive_ip/4 — reserved-IP exclusion (B-079)" do
    test "never returns a reserved IP, even one the hash would otherwise pick" do
      reserved = MapSet.new(["172.20.1.11", "172.20.1.12"])

      # Sweep many hashes; none may land on a reserved address.
      for n <- 1..500 do
        assert {:ok, ip} = NetworkPool.derive_ip("172.20.1.8", 6, "hash-#{n}", reserved)
        refute ip in reserved
        assert ip in NetworkPool.pool_candidates("172.20.1.8", 6)
      end
    end

    test "is deterministic for a given hash + reserved set" do
      reserved = MapSet.new(["172.20.1.11"])
      a = NetworkPool.derive_ip("172.20.1.8", 6, "stable-hash", reserved)
      b = NetworkPool.derive_ip("172.20.1.8", 6, "stable-hash", reserved)
      assert a == b
    end

    test "with no reservations behaves like the plain hash modulo" do
      assert {:ok, ip} = NetworkPool.derive_ip("172.20.1.8", 6, "abc")
      assert ip in NetworkPool.pool_candidates("172.20.1.8", 6)
    end

    test "returns :pool_exhausted when every candidate is reserved" do
      reserved = MapSet.new(NetworkPool.pool_candidates("172.20.1.8", 6))

      assert {:error, :pool_exhausted} =
               NetworkPool.derive_ip("172.20.1.8", 6, "abc", reserved)
    end

    test "a reservation in another subnet does not shrink the pool" do
      reserved = MapSet.new(["172.20.2.11"])
      assert {:ok, ip} = NetworkPool.derive_ip("172.20.1.8", 6, "abc", reserved)
      assert ip in NetworkPool.pool_candidates("172.20.1.8", 6)
    end
  end

  describe "co-located placement IP distinctness (B-409)" do
    # The per-placement dispersion key can still hash two co-located siblings into
    # the same slot (build+parse → .106.36, 2026-07-06). resolve_ip resolves the
    # family in a fixed order and excludes each earlier sibling's IP; the mechanism
    # that guarantees distinctness is derive_ip's exclusion set, exercised here for
    # the exact colliding keys.
    test "excluding an earlier sibling's IP forces a distinct slot" do
      base = "172.20.6.32"
      {:ok, first} = NetworkPool.derive_ip(base, 6, "34028a614646:build", MapSet.new())
      {:ok, second} = NetworkPool.derive_ip(base, 6, "34028a614646:parse", MapSet.new([first]))
      assert first != second
      assert second in NetworkPool.pool_candidates(base, 6)
    end

    test "N siblings resolved with cumulative exclusion are pairwise distinct" do
      base = "172.20.6.32"
      names = ["default", "ingest", "build", "parse"]

      {_taken, ips} =
        Enum.reduce(names, {MapSet.new(), []}, fn name, {taken, acc} ->
          {:ok, ip} = NetworkPool.derive_ip(base, 6, "SAMEHASH:#{name}", taken)
          {MapSet.put(taken, ip), [ip | acc]}
        end)

      assert length(Enum.uniq(ips)) == length(names)
    end
  end
end
