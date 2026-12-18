defmodule OpsCenterWeb.Api.HostFactsControllerTest do
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Domain.Server
  alias OpsCenter.Factory

  require Ash.Query

  @path "/api/internal/host_facts"
  @token "test-internal-token"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @token)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:ops_center, :internal_api_token),
        else: Application.put_env(:ops_center, :internal_api_token, prev)
    end)

    server = Factory.create!(:server, %{name: "hf-srv-#{System.unique_integer([:positive])}"})
    %{server: server}
  end

  defp authed(conn) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("content-type", "application/json")
  end

  defp sample_facts do
    %{
      "pools" => [
        %{
          "name" => "rpool",
          "size_bytes" => 100,
          "alloc_bytes" => 82,
          "free_bytes" => 18,
          "cap_pct" => 82,
          "health" => "ONLINE"
        },
        %{
          "name" => "hot",
          "size_bytes" => 100,
          "alloc_bytes" => 39,
          "free_bytes" => 61,
          "cap_pct" => 39,
          "health" => "ONLINE"
        }
      ],
      "datasets" => [
        %{
          "name" => "rpool/meili",
          "used_bytes" => 133_143_986_176,
          "available_bytes" => 17_179_869_184,
          "quota_bytes" => nil,
          "refreservation_bytes" => nil,
          "usedbysnapshots_bytes" => 231_928_233_984
        }
      ],
      "mounts" => [
        %{
          "mount" => "/",
          "total_bytes" => 100,
          "used_bytes" => 39,
          "avail_bytes" => 61,
          "pct" => 39
        },
        %{
          "mount" => "/var/lib/meilisearch",
          "total_bytes" => 100,
          "used_bytes" => 98,
          "avail_bytes" => 2,
          "pct" => 98
        }
      ],
      "meili" => %{
        "dataset" => "rpool/meili",
        "snapshot_count" => 4,
        "usedbysnapshots_bytes" => 231_928_233_984,
        "newest_hwm" => "1782682446830"
      }
    }
  end

  test "rejects requests without bearer token", %{conn: conn} do
    assert json_response(post(conn, @path, %{}), 401)
  end

  test "404 on unknown server", %{conn: conn} do
    body = %{"server_name" => "nope-#{System.unique_integer([:positive])}", "host_facts" => %{}}
    conn = conn |> authed() |> post(@path, body)
    assert json_response(conn, 404) == %{"error" => "server_not_found"}
  end

  test "200 + upserts HostFact with derived scalars", %{conn: conn, server: server} do
    body = %{
      "kind" => "host_facts",
      "server_name" => server.name,
      "collected_at" => "2026-06-29T13:00:00Z",
      "host_facts" => sample_facts()
    }

    conn = conn |> authed() |> post(@path, body)
    assert json_response(conn, 200) == %{"status" => "ok"}

    row = latest_for(server.name)
    assert row.server_id == server.id
    assert length(row.pools) == 2
    assert length(row.datasets) == 1
    # derived scalars — the two failure classes
    assert row.worst_pool_cap_pct == 82
    assert row.meili_mount_pct == 98
    assert row.meili_snapshot_count == 4
    assert row.meili_usedbysnapshots_bytes == 231_928_233_984
    assert row.collected_at == ~U[2026-06-29 13:00:00Z]
  end

  describe "B-833 meili_recv (the receive side)" do
    test "ingests the recv-base section and lifts its scalars", %{conn: conn, server: server} do
      facts =
        Map.put(sample_facts(), "meili_recv", %{
          "dataset" => "rpool/meili_recvbase",
          "snapshot_count" => 7,
          "usedbysnapshots_bytes" => 27_001_946_112,
          "newest_hwm" => "1785425524155"
        })

      conn =
        conn
        |> authed()
        |> post(@path, %{
          "kind" => "host_facts",
          "server_name" => server.name,
          "collected_at" => "2026-07-30T16:00:00Z",
          "host_facts" => facts
        })

      assert json_response(conn, 200) == %{"status" => "ok"}

      row = latest_for(server.name)
      assert row.meili_recv["dataset"] == "rpool/meili_recvbase"
      assert row.meili_recv_snapshot_count == 7
      assert row.meili_recv_newest_hwm == "1785425524155"

      # The live-clone section is untouched and still describes rpool/meili.
      # On a serving host these legitimately disagree — that is the whole point.
      assert row.meili["dataset"] == "rpool/meili"
      refute row.meili["dataset"] == row.meili_recv["dataset"]
    end

    test "a host with NO recv base reports absence, not zero", %{conn: conn, server: server} do
      # A builder has no recv base. `meili_recv_snapshot_count` must stay nil:
      # a 0 here would read as "received nothing", which is exactly the
      # misreading B-833 removed (serving hosts showed snapshot_count 0 while
      # replication was running fine).
      conn =
        conn
        |> authed()
        |> post(@path, %{
          "kind" => "host_facts",
          "server_name" => server.name,
          "collected_at" => "2026-07-30T16:00:00Z",
          "host_facts" => sample_facts()
        })

      assert json_response(conn, 200) == %{"status" => "ok"}

      row = latest_for(server.name)
      assert row.meili_recv == %{}
      assert is_nil(row.meili_recv_snapshot_count)
      assert is_nil(row.meili_recv_newest_hwm)
    end

    test "a pre-epoch hwm survives as a string rather than becoming nil", %{
      conn: conn,
      server: server
    } do
      facts =
        Map.put(sample_facts(), "meili_recv", %{
          "dataset" => "rpool/meili_recvbase",
          "snapshot_count" => 1,
          "newest_hwm" => "legacy-snap"
        })

      conn =
        conn
        |> authed()
        |> post(@path, %{
          "kind" => "host_facts",
          "server_name" => server.name,
          "collected_at" => "2026-07-30T16:00:00Z",
          "host_facts" => facts
        })

      assert json_response(conn, 200) == %{"status" => "ok"}
      assert latest_for(server.name).meili_recv_newest_hwm == "legacy-snap"
    end
  end

  describe "B-698 services / failed_units" do
    defp post_services(conn, server, services) do
      body = %{
        "kind" => "host_facts",
        "server_name" => server.name,
        "host_facts" => Map.put(sample_facts(), "services", services)
      }

      conn |> authed() |> post(@path, body)
    end

    test "lifts failed units and keeps the raw section", %{conn: conn, server: server} do
      services = %{
        "failed_units" => ["haproxy.service"],
        "units" => %{"haproxy.service" => "failed", "fusebox.service" => "active"}
      }

      assert %{"status" => "ok"} = conn |> post_services(server, services) |> json_response(200)

      row = latest_for(server.name)
      assert row.failed_units == ["haproxy.service"]
      assert row.services["units"]["fusebox.service"] == "active"
    end

    test "a watched unit that is loaded but merely STOPPED still counts", %{
      conn: conn,
      server: server
    } do
      # `inactive` is not `failed`, but a stopped control-plane proxy is just as
      # much an outage — systemd only reports `failed` for a crash.
      services = %{"failed_units" => [], "units" => %{"haproxy.service" => "inactive"}}

      post_services(conn, server, services)
      assert latest_for(server.name).failed_units == ["haproxy.service"]
    end

    test "transient per-VM units are NOT treated as host failures", %{conn: conn, server: server} do
      # Real data from server5 the day this shipped: six `fusebox-vm-*` transient
      # units lingering in `failed` after VM swaps. They are VM lifecycle
      # artifacts (already modelled by replica_states), not host-service
      # failures, and would have false-fired ControlPlaneUnitFailed on day one.
      services = %{
        "failed_units" => [
          "fusebox-vm-example-app-70ff69bda959.service",
          "fusebox-vm-ops-center-9a190bfdb2b8.service",
          "haproxy.service"
        ],
        "units" => %{"haproxy.service" => "failed"}
      }

      post_services(conn, server, services)

      # only the real host service survives; the raw payload keeps everything
      row = latest_for(server.name)
      assert row.failed_units == ["haproxy.service"]
      assert length(row.services["failed_units"]) == 3
    end

    test "a healthy host records no failed units", %{conn: conn, server: server} do
      services = %{
        "failed_units" => [],
        "units" => %{"haproxy.service" => "active", "fusebox.service" => "active"}
      }

      post_services(conn, server, services)
      assert latest_for(server.name).failed_units == []
    end

    test "a payload with no services section is accepted", %{conn: conn, server: server} do
      body = %{
        "kind" => "host_facts",
        "server_name" => server.name,
        "host_facts" => sample_facts()
      }

      assert %{"status" => "ok"} = conn |> authed() |> post(@path, body) |> json_response(200)
      assert latest_for(server.name).failed_units == []
    end
  end

  test "upsert keeps one row per server (latest wins)", %{conn: conn, server: server} do
    base = %{"kind" => "host_facts", "server_name" => server.name, "host_facts" => sample_facts()}

    conn |> authed() |> post(@path, base)

    # second post with meili mount now at 55%
    facts2 =
      put_in(sample_facts(), ["mounts"], [
        %{
          "mount" => "/var/lib/meilisearch",
          "pct" => 55,
          "total_bytes" => 1,
          "used_bytes" => 1,
          "avail_bytes" => 1
        }
      ])

    conn |> authed() |> post(@path, %{base | "host_facts" => facts2})

    rows = Enum.filter(HostFact.list!(authorize?: false), &(&1.server_name == server.name))
    assert length(rows) == 1
    assert hd(rows).meili_mount_pct == 55
  end

  describe "B-822 — a non-fusebox host registering itself" do
    defp unknown_name, do: "b822-unknown-#{System.unique_integer([:positive])}"

    defp server_named(name) do
      Server
      |> Ash.Query.filter(name == ^name)
      |> Ash.read_one!(authorize?: false)
    end

    test "404s for an unknown server when no `server` block is supplied", %{conn: conn} do
      # Unchanged behaviour: a typo'd or stale server_name must NOT conjure a
      # phantom host that then looks like real inventory.
      name = unknown_name()

      conn =
        conn
        |> authed()
        |> post(@path, %{"server_name" => name, "host_facts" => %{}})

      assert json_response(conn, 404)["error"] == "server_not_found"
      assert server_named(name) == nil
    end

    test "registers the host when it declares itself, then accepts its facts", %{conn: conn} do
      # server3's shape: a db_voter with no `servers` row, whose failing
      # db-backup.service was invisible because host_facts 404s without one.
      name = unknown_name()

      conn =
        conn
        |> authed()
        |> post(@path, %{
          "server_name" => name,
          "server" => %{
            "hostname" => name,
            "ip_address" => "203.0.113.13",
            "wireguard_ip" => "10.80.3.1",
            "metadata" => %{"class" => "db_voters", "capabilities" => ["postgres_voter"]}
          },
          "host_facts" => %{
            "services" => %{
              "units" => %{"patroni.service" => "active"},
              "failed_units" => ["db-backup.service"]
            }
          }
        })

      assert json_response(conn, 200)["status"] == "ok"

      server = server_named(name)
      assert server.wireguard_ip == "10.80.3.1"
      assert server.metadata["class"] == "db_voters"

      # A host actively posting facts is not offline. Caught on the real
      # rollout: server3 registered and sat at the resource default `:offline`
      # while reporting every 2 minutes, which anything filtering on status
      # would wrongly have skipped.
      assert server.status == :online

      # And the whole point: its failed unit is now visible to the rule that
      # reads host_facts (ControlPlaneUnitFailed).
      assert "db-backup.service" in latest_for(name).failed_units
    end

    test "B-1189: hardware facts land, so the host is visible to capacity math", %{conn: conn} do
      # Without these the row registers with cpu_count/memory_gb/disk_gb all nil,
      # and HostCapacity (B-1187) resolves capacity to :unknown and fails open —
      # so a self-registered host silently sits outside every capacity check.
      # server3's real numbers.
      name = unknown_name()

      conn =
        conn
        |> authed()
        |> post(@path, %{
          "server_name" => name,
          "server" => %{
            "hostname" => name,
            "ip_address" => "203.0.113.13",
            "wireguard_ip" => "10.80.3.1",
            "metadata" => %{"class" => "db_voters"},
            "cpu_count" => 2,
            "memory_gb" => 3,
            "disk_gb" => 38
          },
          "host_facts" => %{}
        })

      assert json_response(conn, 200)["status"] == "ok"

      server = server_named(name)
      assert server.cpu_count == 2
      assert server.memory_gb == 3
      assert server.disk_gb == 38
    end

    test "B-1189: an older reporter omitting hardware facts still registers", %{conn: conn} do
      # The reporter rolls out on its own schedule, so registration must not
      # depend on the new fields. nil keeps capacity :unknown, which fails OPEN
      # and reads honestly as "not known" — unlike a coerced zero, which would
      # compute a confident and wrong answer.
      name = unknown_name()

      conn =
        conn
        |> authed()
        |> post(@path, %{
          "server_name" => name,
          "server" => %{
            "hostname" => name,
            "ip_address" => "10.0.0.7",
            "wireguard_ip" => "10.80.7.1",
            "metadata" => %{"class" => "compute"}
          },
          "host_facts" => %{}
        })

      assert json_response(conn, 200)["status"] == "ok"
      refute server_named(name).memory_gb
    end

    test "B-1189: a nonsensical hardware value is dropped, not coerced", %{conn: conn} do
      # A wrong capacity number is worse than none: nil fails open and is
      # visible as :unknown, whereas 0 or "lots" would silently produce a
      # confident verdict from garbage.
      name = unknown_name()

      conn =
        conn
        |> authed()
        |> post(@path, %{
          "server_name" => name,
          "server" => %{
            "hostname" => name,
            "ip_address" => "10.0.0.8",
            "wireguard_ip" => "10.80.8.1",
            "metadata" => %{"class" => "compute"},
            "cpu_count" => 0,
            "memory_gb" => "lots",
            "disk_gb" => -5
          },
          "host_facts" => %{}
        })

      assert json_response(conn, 200)["status"] == "ok"

      server = server_named(name)
      refute server.cpu_count
      refute server.memory_gb
      refute server.disk_gb
    end

    test "B-3043/B-1490: an off-mesh vm (vm2) registers WITHOUT a WireGuard address", %{
      conn: conn
    } do
      # The exact payload that 400'd on 2026-09-10: the project_nodes reporter
      # renders wireguard_ip as "" because the host has none.
      name = unknown_name()

      conn =
        conn
        |> authed()
        |> post(@path, %{
          "server_name" => name,
          "server" => %{
            "hostname" => name,
            "ip_address" => "203.0.113.2",
            "wireguard_ip" => "",
            "host_type" => "vm",
            "metadata" => %{"class" => "project_nodes", "capabilities" => []}
          },
          "host_facts" => %{"packages" => %{"openssl" => "3.5.5-1ubuntu3.7"}}
        })

      assert json_response(conn, 200)["status"] == "ok"

      server = server_named(name)
      assert server.host_type == :vm
      # nil, never "": a blank would win every `wireguard_ip || ip_address`.
      assert server.wireguard_ip == nil
      refute Server.fusebox_backed?(server)
    end

    test "B-3043: a reporter that declares no host_type registers as a vm", %{conn: conn} do
      # The reporter is the agentless transport; an older template sends no type.
      name = unknown_name()

      post(authed(conn), @path, %{
        "server_name" => name,
        "server" => %{
          "hostname" => name,
          "ip_address" => "10.0.0.3",
          "wireguard_ip" => "10.80.3.1"
        },
        "host_facts" => %{}
      })

      assert server_named(name).host_type == :vm
    end

    test "B-3043: a declared server without a WireGuard address is refused", %{conn: conn} do
      name = unknown_name()

      conn =
        conn
        |> authed()
        |> post(@path, %{
          "server_name" => name,
          "server" => %{"hostname" => name, "ip_address" => "10.0.0.4", "host_type" => "server"},
          "host_facts" => %{}
        })

      assert json_response(conn, 400)["error"] =~ "wireguard_ip"
      assert server_named(name) == nil
    end

    test "refuses a half-declared server rather than creating a broken row", %{conn: conn} do
      name = unknown_name()

      conn =
        conn
        |> authed()
        |> post(@path, %{
          "server_name" => name,
          "server" => %{"hostname" => name},
          "host_facts" => %{}
        })

      assert json_response(conn, 400)["error"] =~ "ip_address"
      assert server_named(name) == nil
    end

    test "B-1189: an ALREADY-KNOWN host still refreshes its declared facts", %{conn: conn} do
      # The bug this closes: registration used to short-circuit the instant the
      # host existed, so `upsert_fields` could never fire and a row went stale
      # forever. Caught in production — after teaching the reporter to send
      # hardware facts, server3's row stayed nil because server3 already existed.
      name = unknown_name()

      base = %{
        "hostname" => name,
        "ip_address" => "10.0.0.5",
        "wireguard_ip" => "10.80.5.1",
        "metadata" => %{"class" => "db_voters"}
      }

      # First sighting, no hardware facts (an older reporter).
      post(authed(conn), @path, %{"server_name" => name, "server" => base, "host_facts" => %{}})
      refute server_named(name).memory_gb

      # The reporter is upgraded and now declares its hardware. The host is
      # already known, which is exactly the case that used to be skipped.
      declared = Map.merge(base, %{"cpu_count" => 2, "memory_gb" => 3, "disk_gb" => 38})

      conn =
        post(authed(conn), @path, %{
          "server_name" => name,
          "server" => declared,
          "host_facts" => %{}
        })

      assert json_response(conn, 200)["status"] == "ok"

      server = server_named(name)
      assert server.cpu_count == 2
      assert server.memory_gb == 3
      assert server.disk_gb == 38
    end

    test "B-1189: a malformed block never makes a KNOWN host unreachable", %{conn: conn} do
      # Now that every declared report upserts, a reporter bug could otherwise
      # turn into a monitoring blackout for a host that is reporting fine.
      name = unknown_name()

      good = %{
        "hostname" => name,
        "ip_address" => "10.0.0.6",
        "wireguard_ip" => "10.80.6.1",
        "metadata" => %{"class" => "compute"}
      }

      post(authed(conn), @path, %{"server_name" => name, "server" => good, "host_facts" => %{}})

      # Same host, now sending a half-declared block.
      conn =
        post(authed(conn), @path, %{
          "server_name" => name,
          "server" => %{"hostname" => name},
          "host_facts" => %{"services" => %{"failed_units" => ["db-backup.service"]}}
        })

      # Accepted against the existing row — the facts still land.
      assert json_response(conn, 200)["status"] == "ok"
      assert "db-backup.service" in latest_for(name).failed_units
    end

    test "re-registering refreshes metadata but never resurrects operator status", %{conn: conn} do
      name = unknown_name()

      decl = %{
        "hostname" => name,
        "ip_address" => "10.0.0.9",
        "wireguard_ip" => "10.80.9.1",
        "metadata" => %{"class" => "db_voters"}
      }

      post(authed(conn), @path, %{"server_name" => name, "server" => decl, "host_facts" => %{}})

      # An operator drains the host.
      name
      |> server_named()
      |> Ash.Changeset.for_update(:update, %{status: :draining}, authorize?: false)
      |> Ash.update!()

      # The reporter keeps reporting; it must not undo that.
      post(authed(conn), @path, %{"server_name" => name, "server" => decl, "host_facts" => %{}})

      assert server_named(name).status == :draining
    end
  end

  describe "B-1479 — the inventory a non-fusebox host reports" do
    # These three travel together and are useless apart. `HostPackageScan`
    # selects the advisory feed BY RELEASE and refuses rather than guessing, so
    # packages without os_release are packages nothing will ever scan.
    #
    # That shipped for one deploy: the attribute and the accept list were added,
    # the controller line was not, and the only symptom was an empty column that
    # nothing complained about — a host reporting 589 packages and being scanned
    # for none of them. Exactly the silence this programme keeps finding.

    test "packages, python_packages and os_release are all persisted", %{
      conn: conn,
      server: server
    } do
      facts = %{
        "packages" => %{"openssl" => "3.5.4-1ubuntu1", "curl" => "8.18.0-1ubuntu2.5"},
        "python_packages" => %{"urllib3" => "2.7.0", "patroni" => "4.1.3"},
        "os_release" => %{"codename" => "resolute", "version_id" => "26.04"}
      }

      conn = post(authed(conn), @path, %{"server_name" => server.name, "host_facts" => facts})
      assert json_response(conn, 200)

      row = latest_for(server.name)

      assert row.packages == %{"openssl" => "3.5.4-1ubuntu1", "curl" => "8.18.0-1ubuntu2.5"}
      assert row.python_packages == %{"urllib3" => "2.7.0", "patroni" => "4.1.3"}

      # The one that was dropped. Without it the two above are unscannable.
      # B-2728: stored normalised — a legacy nameless report gains its distro.
      assert row.os_release == %{
               "name" => "ubuntu",
               "codename" => "resolute",
               "version_id" => "26.04"
             }
    end

    test "B-2728: a Debian host's os_release is stored with its distro name", %{
      conn: conn,
      server: server
    } do
      facts = %{
        "packages" => %{"openssl" => "3.5.1-1+deb13u1"},
        "os_release" => %{"name" => "debian", "codename" => "trixie", "version_id" => "13"}
      }

      conn = post(authed(conn), @path, %{"server_name" => server.name, "host_facts" => facts})
      assert json_response(conn, 200)

      assert latest_for(server.name).os_release ==
               %{"name" => "debian", "codename" => "trixie", "version_id" => "13"}
    end

    test "a host that reports no inventory gets empty maps, not nil", %{
      conn: conn,
      server: server
    } do
      conn = post(authed(conn), @path, %{"server_name" => server.name, "host_facts" => %{}})
      assert json_response(conn, 200)

      row = latest_for(server.name)

      # Empty is the attribute default and means "never reported one".
      # `HostPackageScan.reported_inventory?/2` treats an empty map as NOT a
      # reported inventory, so this cannot be mistaken for a clean host.
      assert row.packages == %{}
      assert row.python_packages == %{}
      assert row.os_release == %{}
    end

    test "a non-map inventory section is coerced to empty rather than crashing", %{
      conn: conn,
      server: server
    } do
      facts = %{"packages" => "not-a-map", "os_release" => ["also", "wrong"]}

      conn = post(authed(conn), @path, %{"server_name" => server.name, "host_facts" => facts})
      assert json_response(conn, 200)

      row = latest_for(server.name)
      assert row.packages == %{}
      assert row.os_release == %{}
    end
  end

  defp latest_for(name) do
    [authorize?: false] |> HostFact.list!() |> Enum.find(&(&1.server_name == name))
  end
end
