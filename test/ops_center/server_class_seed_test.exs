defmodule OpsCenter.ServerClassSeedTest do
  @moduledoc """
  B-822 item 1 / B-866 — every live host must carry its class + capabilities.

  A half-populated host-class model is worse than an empty one: it looks
  queryable and silently is not, so code that wants "can this host hold an
  artifact?" reaches for `status != :offline` instead. That is exactly what
  stalled ArtifactGc against voter-1 (a `db_voters` host, perfectly online,
  structurally no fusebox) for 2.7 days.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Server
  alias OpsCenter.Factory

  setup do
    OpsCenter.FleetSeedFixture.install()
  end

  defp seed, do: OpsCenter.Release.do_seed_server_classes()

  defp reload(name) do
    {:ok, s} = Server.by_name(name, authorize?: false)
    s
  end

  test "fills class + capabilities on a row that has none (the compute-1/compute-2 case)" do
    Factory.create!(:server, %{name: "compute-1", metadata: %{}})

    seed()

    meta = reload("compute-1").metadata
    assert meta["class"] == "compute"
    assert "fusebox" in meta["capabilities"]
    assert "firecracker" in meta["capabilities"]
  end

  test "a db_voter is declared WITHOUT fusebox — the distinction ArtifactGc needed" do
    Factory.create!(:server, %{name: "voter-1", metadata: %{}})

    seed()

    meta = reload("voter-1").metadata
    assert meta["class"] == "db_voters"
    assert Enum.sort(meta["capabilities"]) == ~w(postgres_voter tarsnap_backup)
    refute "fusebox" in meta["capabilities"]
    refute "firecracker" in meta["capabilities"]
  end

  test "is idempotent — re-running changes nothing" do
    Factory.create!(:server, %{name: "build-1", metadata: %{}})

    seed()
    first = reload("build-1").metadata
    seed()

    assert reload("build-1").metadata == first
  end

  test "merges rather than replaces — a key another writer owns survives" do
    Factory.create!(:server, %{name: "build-2", metadata: %{"owned_elsewhere" => "keep me"}})

    seed()

    meta = reload("build-2").metadata
    assert meta["owned_elsewhere"] == "keep me"
    assert meta["class"] == "build_hosts"
  end

  test "does NOT create a row for a host that has never reported" do
    # A missing host is a real absence to investigate, not one to conjure —
    # the same rule get_or_register_server/2 enforces on the ingest side.
    seed()

    assert {:error, _} = Server.by_name("compute-1", authorize?: false)
  end

  describe "B-822 item 2 — decommissioned hosts" do
    test "marks old-1/old-2 as decommissioned, with the date" do
      # Decommissioned 2026-06-17 (B-168). Marked rather than deleted so that we
      # ran them, and when they stopped, survives — while no longer reading as
      # live inventory during an incident.
      Factory.create!(:server, %{name: "old-1", status: :offline, metadata: %{}})

      seed()

      meta = reload("old-1").metadata
      assert meta["class"] == "decommissioned"
      assert meta["decommissioned_on"] == "2026-06-17"
      assert meta["capabilities"] == []
    end

    test "does NOT resurrect status — :offline is what every consumer filters on" do
      Factory.create!(:server, %{name: "old-2", status: :offline, metadata: %{}})

      seed()

      assert reload("old-2").status == :offline
    end

    test "a decommissioned host declares no fusebox, so ArtifactGc still skips it" do
      Factory.create!(:server, %{name: "old-1", status: :offline, metadata: %{}})

      seed()

      refute "fusebox" in reload("old-1").metadata["capabilities"]
    end
  end

  test "every declared class names fusebox iff the host actually runs it" do
    for name <- ~w(compute-1 compute-2 build-1 build-2 voter-1) do
      Factory.create!(:server, %{name: name, metadata: %{}})
    end

    seed()

    fusebox_hosts =
      Enum.filter(
        ~w(compute-1 compute-2 build-1 build-2 voter-1),
        &("fusebox" in reload(&1).metadata["capabilities"])
      )

    # This is the fleet's real shape and the thing B-866 turned on: voter-1 is
    # the one live host that is NOT a fusebox host.
    assert Enum.sort(fusebox_hosts) == ~w(build-1 build-2 compute-1 compute-2)
  end

  test "B-3043: the seed declares host_type — voter-1 is a vm, the compute pair are servers" do
    Factory.create!(:server, %{name: "voter-1", metadata: %{}})
    Factory.create!(:server, %{name: "compute-1", metadata: %{}})

    seed()

    assert reload("voter-1").host_type == :vm
    assert reload("compute-1").host_type == :server
  end

  test "with no fleet configured nothing is seeded" do
    Application.delete_env(:ops_center, :fleet_seed)
    Factory.create!(:server, %{name: "compute-1", metadata: %{}})
    seed()
    assert reload("compute-1").metadata == %{}
  end
end
