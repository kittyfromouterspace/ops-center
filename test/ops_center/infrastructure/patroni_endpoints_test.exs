defmodule OpsCenter.Infrastructure.PatroniEndpointsTest do
  @moduledoc """
  B-2839: the `:8008` poll list is scoped to hosts that actually RUN Patroni.

  The unscoped list dialled every server row's WireGuard IP — build hosts
  refused (:8008 has no listener, ~46 econnrefused/day each) and the two
  decommissioned servers were unreachable (~48 ehostunreach/day each), all
  counted by the transport_error_class log rule. Patroni runs exactly where
  the postgres capability is (compute members: `postgres`; raft voters:
  `postgres_voter`).
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Infrastructure.Patroni

  setup do
    prev = Application.get_env(:ops_center, :patroni_rest_endpoints)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :patroni_rest_endpoints, prev),
        else: Application.delete_env(:ops_center, :patroni_rest_endpoints)
    end)

    # The registry path (the code under test) only runs with NO override set.
    Application.delete_env(:ops_center, :patroni_rest_endpoints)

    :ok
  end

  defp server!(name, class, capabilities) do
    OpsCenter.Factory.create!(:server, %{
      name: name,
      hostname: name,
      metadata: %{class: class, capabilities: capabilities}
    })
  end

  test "only postgres-capable servers are polled" do
    server!("server9", "compute", ["firecracker", "postgres", "haproxy_serve"])
    server!("server10", "db_voters", ["postgres_voter"])
    server!("server11", "build_hosts", ["firecracker", "meili_build", "runner"])

    ips = Patroni.endpoints()

    assert "10.80.9.1" in ips
    assert "10.80.10.1" in ips
    # Build hosts are out — :8008 has no listener there.
    refute "10.80.11.1" in ips
  end

  test "decommissioned servers without postgres capabilities are out" do
    server!("server12", "decommissioned", [])

    refute "10.80.12.1" in Patroni.endpoints()
  end

  test "an explicit :patroni_rest_endpoints config still overrides the registry" do
    Application.put_env(:ops_center, :patroni_rest_endpoints, ["10.9.9.9"])

    assert Patroni.endpoints() == ["10.9.9.9"]
  end
end
