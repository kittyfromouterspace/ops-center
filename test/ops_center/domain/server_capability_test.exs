defmodule OpsCenter.Domain.ServerCapabilityTest do
  @moduledoc """
  B-959 — the accessor B-822 seeded the data for and nothing ever used.

  `metadata.capabilities` has been queryable since the host classes were seeded,
  but `lib/` contained no way to ask, so callers guessed from `status` instead.
  The guess is always wrong in the same direction — an online host is assumed to
  do everything — and it has now cost two incidents: ArtifactGc stalled against
  server3 for 2.7 days (B-866), and the ManagedUnit converger RPC'd a fusebox
  onto that same Patroni voter every 2 minutes from both nodes (B-959), which an
  operator reasonably read as ops_center fighting over leadership.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Server
  alias OpsCenter.Factory

  describe "capability?/2" do
    test "true when the host declares it" do
      server = %{metadata: %{"capabilities" => ~w(firecracker fusebox postgres)}}

      assert Server.capability?(server, "fusebox")
      assert Server.capability?(server, "firecracker")
    end

    test "a db_voter does NOT have fusebox — the distinction the whole field exists for" do
      server = %{
        metadata: %{"class" => "db_voters", "capabilities" => ~w(postgres_voter tarsnap_backup)}
      }

      refute Server.capability?(server, "fusebox")
      refute Server.capability?(server, "firecracker")
      assert Server.capability?(server, "postgres_voter")
    end

    test "an unpopulated host claims nothing rather than everything" do
      # The direction matters: the caller's next move is to USE the capability,
      # so an unknown must not read as permission.
      refute Server.capability?(%{metadata: %{}}, "fusebox")
      refute Server.capability?(%{metadata: nil}, "fusebox")
      refute Server.capability?(%{}, "fusebox")
      refute Server.capability?(nil, "fusebox")
    end

    test "malformed capabilities do not crash the caller and do not grant" do
      refute Server.capability?(%{metadata: %{"capabilities" => "fusebox"}}, "fusebox")
      refute Server.capability?(%{metadata: %{"capabilities" => nil}}, "fusebox")
    end
  end

  describe "names_with_capability/1" do
    test "returns only the hosts that actually run fusebox" do
      Factory.create!(:server, %{
        name: "server4",
        metadata: %{"class" => "compute", "capabilities" => ~w(firecracker fusebox)}
      })

      Factory.create!(:server, %{
        name: "server3",
        metadata: %{"class" => "db_voters", "capabilities" => ~w(postgres_voter tarsnap_backup)}
      })

      {:ok, hosts} = Server.names_with_capability("fusebox")

      assert MapSet.member?(hosts, "server4")

      refute MapSet.member?(hosts, "server3"),
             "server3 is a Patroni voter — RPCing a fusebox at it is B-959"
    end

    test "an online host with no capabilities declared is still not fusebox-capable" do
      Factory.create!(:server, %{name: "server9", status: :online, metadata: %{}})

      {:ok, hosts} = Server.names_with_capability("fusebox")

      refute MapSet.member?(hosts, "server9"),
             "online must never stand in for capable — that substitution is B-866"
    end
  end

  describe "B-3043 host_type" do
    test "fusebox_backed?/1 answers from the declared type" do
      assert Server.fusebox_backed?(%{host_type: :server})
      refute Server.fusebox_backed?(%{host_type: :vm})
    end

    test "a :vm is never fusebox-backed even if its capability list says otherwise" do
      # The declared type wins: a stray capability must not route an RPC at a VM.
      refute Server.fusebox_backed?(%{host_type: :vm, metadata: %{"capabilities" => ["fusebox"]}})
    end

    test "a fixture without host_type falls back to the capability, never to true" do
      assert Server.fusebox_backed?(%{metadata: %{"capabilities" => ["fusebox"]}})
      refute Server.fusebox_backed?(%{metadata: %{"capabilities" => ["postgres_voter"]}})
      refute Server.fusebox_backed?(%{})
      refute Server.fusebox_backed?(nil)
    end

    test "a :server must carry its WireGuard address" do
      assert {:error, _} =
               Server.create(
                 %{
                   name: "server9",
                   hostname: "server9",
                   ip_address: "10.0.0.9",
                   host_type: :server
                 },
                 authorize?: false
               )
    end

    test "an off-mesh :vm registers with wireguard_ip nil (B-1490)" do
      {:ok, vm} =
        Server.create(
          %{name: "vm2", hostname: "vm2", ip_address: "203.0.113.2", host_type: :vm},
          authorize?: false
        )

      assert vm.host_type == :vm
      assert vm.wireguard_ip == nil
      refute Server.fusebox_backed?(vm)
    end

    test "fusebox_backed_names/0 lists only :server hosts" do
      Factory.create!(:server, %{name: "server4", host_type: :server})
      Factory.create!(:server, %{name: "server3", host_type: :vm})

      {:ok, names} = Server.fusebox_backed_names()

      assert MapSet.member?(names, "server4")
      refute MapSet.member?(names, "server3")
    end
  end
end
