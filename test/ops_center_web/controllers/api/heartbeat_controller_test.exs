defmodule OpsCenterWeb.Api.HeartbeatControllerTest do
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Domain.Metric
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory

  @path "/api/internal/heartbeat"
  @token "test-internal-token"

  setup do
    prev = Application.get_env(:ops_center, :internal_api_token)
    Application.put_env(:ops_center, :internal_api_token, @token)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:ops_center, :internal_api_token),
        else: Application.put_env(:ops_center, :internal_api_token, prev)
    end)

    project = Factory.create!(:project, %{slug: "hb-#{System.unique_integer([:positive])}"})

    server =
      Factory.create!(:server, %{
        name: "hb-srv-#{System.unique_integer([:positive])}"
      })

    %{project: project, server: server}
  end

  defp authed(conn) do
    conn
    |> put_req_header("authorization", "Bearer #{@token}")
    |> put_req_header("content-type", "application/json")
  end

  test "rejects requests without bearer token", %{conn: conn} do
    conn = post(conn, @path, %{})
    assert json_response(conn, 401)
  end

  test "rejects requests with wrong bearer token", %{conn: conn} do
    conn =
      conn
      |> put_req_header("authorization", "Bearer wrong")
      |> post(@path, %{})

    assert json_response(conn, 401)
  end

  test "200 + creates ReplicaState on valid heartbeat", %{
    conn: conn,
    project: project,
    server: server
  } do
    body = %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "test-vm-1",
      "observed_version" => "deadbeef",
      "observed_config_hash" => "cafef00d",
      "health" => "ok",
      "cluster_peers" => ["node@10.0.0.1"]
    }

    conn = conn |> authed() |> post(@path, body)
    # B-387: the response now reflects the project's desired_version (nil here —
    # this test creates no ProjectIntent) so the in-VM sender can self-drain.
    # B-639: `drain` reflects whether the host is being vacated (false here).
    assert json_response(conn, 200) == %{
             "status" => "ok",
             "desired_version" => nil,
             "drain" => false
           }

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.vm_name == "test-vm-1"
    assert replica.observed_version == "deadbeef"
    assert replica.observed_config_hash == "cafef00d"
    assert replica.health == :ok
    assert replica.cluster_peers == ["node@10.0.0.1"]
    assert replica.last_heartbeat_at
  end

  test "B-639: reflects drain=true when the host is being vacated (Server.status == :draining)",
       %{
         conn: conn,
         project: project
       } do
    draining_server =
      Factory.create!(:server, %{
        name: "hb-drain-#{System.unique_integer([:positive])}",
        status: :draining
      })

    body = %{
      "project_slug" => project.slug,
      "server_name" => draining_server.name,
      "vm_name" => "vacating-vm",
      "health" => "ok"
    }

    conn = conn |> authed() |> post(@path, body)
    assert %{"status" => "ok", "drain" => true} = json_response(conn, 200)
  end

  test "B-387: persists draining/drain_safe from an in-VM heartbeat", %{
    conn: conn,
    project: project,
    server: server
  } do
    body = %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      # in-VM heartbeat (no observed_version): carries the self-drain signal
      "vm_name" => "drain-vm@10.0.0.9",
      "health" => "ok",
      "draining" => true,
      "drain_safe" => true
    }

    conn |> authed() |> post(@path, body)

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.draining == true
    assert replica.drain_safe == true
  end

  test "second heartbeat upserts the same replica row", %{
    conn: conn,
    project: project,
    server: server
  } do
    base = %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "vm-a",
      "health" => "ok",
      "observed_version" => "v1",
      "observed_config_hash" => "c1"
    }

    conn |> authed() |> post(@path, base)
    conn |> authed() |> post(@path, %{base | "vm_name" => "vm-b", "observed_version" => "v2"})

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.vm_name == "vm-b"
    assert replica.observed_version == "v2"
  end

  test "heartbeat that omits observed_version preserves the existing value", %{
    conn: conn,
    project: project,
    server: server
  } do
    fusebox_body = %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "vm-from-fusebox",
      "health" => "ok",
      "observed_version" => "fusebox-hash",
      "observed_config_hash" => "fusebox-cfg"
    }

    in_vm_body = %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "vm-from-app",
      "health" => "ok"
    }

    conn |> authed() |> post(@path, fusebox_body)
    conn |> authed() |> post(@path, in_vm_body)

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.vm_name == "vm-from-fusebox"
    assert replica.observed_version == "fusebox-hash"
    assert replica.observed_config_hash == "fusebox-cfg"
  end

  test "heartbeat with empty-string observed_version is treated as absent", %{
    conn: conn,
    project: project,
    server: server
  } do
    conn
    |> authed()
    |> post(@path, %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "v1",
      "health" => "ok",
      "observed_version" => "real-hash"
    })

    conn
    |> authed()
    |> post(@path, %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "v2",
      "health" => "ok",
      "observed_version" => ""
    })

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.observed_version == "real-hash"
  end

  test "404 for unknown project", %{conn: conn, server: server} do
    body = %{
      "project_slug" => "nope",
      "server_name" => server.name,
      "vm_name" => "x",
      "health" => "ok"
    }

    conn = conn |> authed() |> post(@path, body)
    assert json_response(conn, 404)["error"] == "project_not_found"
  end

  test "404 for unknown server", %{conn: conn, project: project} do
    body = %{
      "project_slug" => project.slug,
      "server_name" => "ghost",
      "vm_name" => "x",
      "health" => "ok"
    }

    conn = conn |> authed() |> post(@path, body)
    assert json_response(conn, 404)["error"] == "server_not_found"
  end

  test "400 for invalid health value", %{conn: conn, project: project, server: server} do
    body = %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "x",
      "health" => "weird"
    }

    conn = conn |> authed() |> post(@path, body)
    assert json_response(conn, 400)
  end

  test "400 for missing fields", %{conn: conn, project: project} do
    body = %{"project_slug" => project.slug}
    conn = conn |> authed() |> post(@path, body)
    assert json_response(conn, 400)
  end

  # B-015 identity-divergence gate

  test "Fusebox heartbeat with matching vm_name hex and observed_version keeps health :ok", %{
    conn: conn,
    project: project,
    server: server
  } do
    body = %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "my-app-0efe0014c623",
      "observed_version" => "0efe0014c623abc123456789",
      "observed_config_hash" => "cfg",
      "health" => "ok"
    }

    conn |> authed() |> post(@path, body)

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.health == :ok
  end

  test "Fusebox heartbeat with mismatched vm_name hex sets health :divergent", %{
    conn: conn,
    project: project,
    server: server
  } do
    body = %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "my-app-0efe0014c623",
      "observed_version" => "deadbeef000000000000000000",
      "observed_config_hash" => "cfg",
      "health" => "ok"
    }

    conn |> authed() |> post(@path, body)

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.health == :divergent
  end

  test "in-VM heartbeat stores beam_node_name", %{
    conn: conn,
    project: project,
    server: server
  } do
    # Set up via a Fusebox heartbeat first
    conn
    |> authed()
    |> post(@path, %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "my-app-0efe0014c623",
      "observed_version" => "0efe0014c623abc123456789",
      "health" => "ok"
    })

    # In-VM heartbeat (no observed_version) sends BEAM node name as vm_name
    conn
    |> authed()
    |> post(@path, %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "my_app_0efe0014c623@10.10.1.42",
      "health" => "ok"
    })

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.beam_node_name == "my_app_0efe0014c623@10.10.1.42"
    # vm_name unchanged (not clobbered by in-VM heartbeat)
    assert replica.vm_name == "my-app-0efe0014c623"
    # B-284: the in-VM heartbeat stamps app_last_heartbeat_at (proof the app is
    # alive), and the prior Fusebox pump heartbeat did NOT set it.
    assert %DateTime{} = replica.app_last_heartbeat_at
  end

  test "B-284: a Fusebox pump heartbeat does NOT set app_last_heartbeat_at", %{
    conn: conn,
    project: project,
    server: server
  } do
    # Pump heartbeats carry observed_version; they must never write the in-VM
    # app clock, or the pump could mask a dead app as converged.
    conn
    |> authed()
    |> post(@path, %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "my-app-0efe0014c623",
      "observed_version" => "0efe0014c623abc123456789",
      "health" => "ok"
    })

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert is_nil(replica.app_last_heartbeat_at)
  end

  test "B-103: in-VM heartbeat persists migrations_pending; absent key doesn't clobber", %{
    conn: conn,
    project: project,
    server: server
  } do
    # In-VM heartbeat reporting 6 pending migrations
    conn
    |> authed()
    |> post(@path, %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "my_app_0efe0014c623@10.10.1.42",
      "health" => "ok",
      "migrations_pending" => 6
    })

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.migrations_pending == 6

    # A heartbeat that OMITS the key (Fusebox pump, or an old
    # ops_center_runtime) must not clobber the reported value.
    conn
    |> authed()
    |> post(@path, %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "my-app-0efe0014c623",
      "observed_version" => "0efe0014c623abc123456789",
      "health" => "ok"
    })

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.migrations_pending == 6

    # And a fresh in-VM report can clear it back to 0 (migrate ran).
    conn
    |> authed()
    |> post(@path, %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "my_app_0efe0014c623@10.10.1.42",
      "health" => "ok",
      "migrations_pending" => 0
    })

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.migrations_pending == 0
  end

  test "B-149: in-VM heartbeat persists mem_available_mb; absent key doesn't clobber", %{
    conn: conn,
    project: project,
    server: server
  } do
    # In-VM heartbeat reporting guest memory incl. MemAvailable.
    conn
    |> authed()
    |> post(@path, %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "my_app_0efe0014c623@10.10.1.42",
      "health" => "ok",
      "mem_used_mb" => 256,
      "mem_total_mb" => 512,
      "mem_available_mb" => 256
    })

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.mem_available_mb == 256

    # A heartbeat that OMITS the key (Fusebox pump, or an older
    # ops_center_runtime without B-149) must not clobber the reported value.
    conn
    |> authed()
    |> post(@path, %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "my-app-0efe0014c623",
      "observed_version" => "0efe0014c623abc123456789",
      "health" => "ok"
    })

    {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
    assert replica.mem_available_mb == 256
  end

  # B-170: host CPU/mem/disk ride the fusebox bare-metal heartbeat and are
  # persisted as per-server Metric rows (replacing the node_exporter →
  # VictoriaMetrics pipeline).
  test "host_* keys persist per-server Metric rows", %{
    conn: conn,
    project: project,
    server: server
  } do
    require Ash.Query

    conn
    |> authed()
    |> post(@path, %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "fusebox@server4",
      "observed_version" => "deadbeef",
      "health" => "ok",
      "host_cpu_pct" => 12.5,
      "host_mem_pct" => 63.0,
      "host_disk_pct" => 91
    })

    metrics =
      Metric
      |> Ash.Query.filter(server_id == ^server.id)
      |> Ash.read!(authorize?: false)
      |> Map.new(&{&1.metric_type, &1.value})

    assert metrics[:cpu] == 12.5
    assert metrics[:memory] == 63.0
    assert metrics[:disk] == 91.0
  end

  test "B-2567: host metrics persist at most once a minute per server", %{
    conn: conn,
    project: project,
    server: server
  } do
    require Ash.Query

    beat = fn cpu ->
      conn
      |> authed()
      |> post(@path, %{
        "project_slug" => project.slug,
        "server_name" => server.name,
        "vm_name" => "fusebox@server4",
        "observed_version" => "deadbeef",
        "health" => "ok",
        "host_cpu_pct" => cpu,
        "host_mem_pct" => 50.0,
        "host_load1" => 1.0
      })
    end

    beat.(10.0)
    beat.(20.0)
    beat.(30.0)

    rows =
      Metric
      |> Ash.Query.filter(server_id == ^server.id)
      |> Ash.read!(authorize?: false)

    # one heartbeat's worth (cpu, memory, load-1), not three
    assert rows |> Enum.map(& &1.metric_type) |> Enum.sort() == [:cpu, :load, :memory]
    assert Enum.find(rows, &(&1.metric_type == :cpu)).value == 10.0
  end

  test "heartbeat without host_* keys writes no Metric rows", %{
    conn: conn,
    project: project,
    server: server
  } do
    require Ash.Query

    conn
    |> authed()
    |> post(@path, %{
      "project_slug" => project.slug,
      "server_name" => server.name,
      "vm_name" => "test-vm-1",
      "observed_version" => "deadbeef",
      "health" => "ok"
    })

    metrics =
      Metric
      |> Ash.Query.filter(server_id == ^server.id)
      |> Ash.read!(authorize?: false)

    assert metrics == []
  end

  describe "B-396 placement_name (observed-key re-key, step d2)" do
    test "a heartbeat without placement_name defaults to \"default\"", %{
      conn: conn,
      project: project,
      server: server
    } do
      conn
      |> authed()
      |> post(@path, %{
        "project_slug" => project.slug,
        "server_name" => server.name,
        "vm_name" => "hb-vm",
        "observed_version" => "deadbeef",
        "health" => "ok"
      })

      {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
      assert replica.placement_name == "default"
    end

    test "two placements on ONE (project, server) produce two distinct rows", %{
      conn: conn,
      project: project,
      server: server
    } do
      require Ash.Query

      for {name, hash} <- [{"web", "aaaaaaaaaaaa"}, {"ingest", "bbbbbbbbbbbb"}] do
        conn
        |> authed()
        |> post(@path, %{
          "project_slug" => project.slug,
          "server_name" => server.name,
          "placement_name" => name,
          "vm_name" => "hb-vm-#{name}",
          "observed_version" => hash,
          "health" => "ok"
        })
      end

      rows =
        ReplicaState
        |> Ash.Query.filter(project_id == ^project.id and server_id == ^server.id)
        |> Ash.read!(authorize?: false)

      assert length(rows) == 2
      assert rows |> Enum.map(& &1.placement_name) |> Enum.sort() == ["ingest", "web"]
    end

    test "re-recording the same placement upserts (no duplicate row)", %{
      conn: conn,
      project: project,
      server: server
    } do
      require Ash.Query

      for hash <- ["v1", "v2"] do
        conn
        |> authed()
        |> post(@path, %{
          "project_slug" => project.slug,
          "server_name" => server.name,
          "placement_name" => "web",
          "vm_name" => "hb-vm-web",
          "observed_version" => hash,
          "health" => "ok"
        })
      end

      rows =
        ReplicaState
        |> Ash.Query.filter(project_id == ^project.id and server_id == ^server.id)
        |> Ash.read!(authorize?: false)

      assert length(rows) == 1
      assert hd(rows).observed_version == "v2"
    end
  end

  describe "B-471: phantom placement rejection" do
    alias OpsCenter.Domain.Placement

    setup %{project: project} do
      # Compose the project: a "default" (web) placement on web_server, and a
      # named "ingest" placement on role_server (NO default there).
      web_server =
        Factory.create!(:server, %{name: "hb-web-#{System.unique_integer([:positive])}"})

      role_server =
        Factory.create!(:server, %{name: "hb-role-#{System.unique_integer([:positive])}"})

      Placement.create!(
        %{
          project_id: project.id,
          server_name: web_server.name,
          name: "default",
          role: "web",
          health_check_strategy: :http
        },
        authorize?: false
      )

      Placement.create!(
        %{
          project_id: project.id,
          server_name: role_server.name,
          name: "ingest",
          role: "ingest",
          health_check_strategy: :heartbeat
        },
        authorize?: false
      )

      %{web_server: web_server, role_server: role_server}
    end

    test "drops a placement-less heartbeat on a server with only named placements", %{
      conn: conn,
      project: project,
      role_server: role_server
    } do
      body = %{
        "project_slug" => project.slug,
        "server_name" => role_server.name,
        "vm_name" => "example_app_x@10.0.0.5",
        "health" => "ok"
      }

      conn = conn |> authed() |> post(@path, body)
      assert %{"status" => "ignored", "reason" => "unknown_placement"} = json_response(conn, 200)

      # No phantom (project, role_server, "default") replica_state was created.
      assert {:error, _} = ReplicaState.for_replica(project.id, role_server.id, authorize?: false)
    end

    test "accepts a placement-less heartbeat where a default placement exists", %{
      conn: conn,
      project: project,
      web_server: web_server
    } do
      body = %{
        "project_slug" => project.slug,
        "server_name" => web_server.name,
        "vm_name" => "web@10.0.0.6",
        "health" => "ok"
      }

      conn = conn |> authed() |> post(@path, body)
      assert %{"status" => "ok"} = json_response(conn, 200)

      assert {:ok, _replica} =
               ReplicaState.for_replica(project.id, web_server.id, authorize?: false)
    end

    test "accepts an explicit named-placement heartbeat", %{
      conn: conn,
      project: project,
      role_server: role_server
    } do
      body = %{
        "project_slug" => project.slug,
        "server_name" => role_server.name,
        "vm_name" => "example_app_x@10.0.0.7",
        "placement_name" => "ingest",
        "health" => "ok"
      }

      conn = conn |> authed() |> post(@path, body)
      assert %{"status" => "ok"} = json_response(conn, 200)

      assert {:ok, _replica} =
               ReplicaState.for_replica(project.id, role_server.id, authorize?: false)
    end
  end

  describe "B-982 app_probe — host-side liveness attestation" do
    # The single-writer contract matters more than the happy path here. The
    # whole value of this field is that it was measured from OUTSIDE the VM,
    # over a path the guest's own heartbeat cannot use; a guest that could
    # attest to its own reachability would be worth nothing.

    defp fusebox_hb(project, server, extra) do
      Map.merge(
        %{
          "project_slug" => project.slug,
          "server_name" => server.name,
          "vm_name" => "probe-vm-1",
          # presence of observed_version is what marks a heartbeat as
          # Fusebox-sourced (manifest §3.3)
          "observed_version" => "deadbeef",
          "health" => "ok"
        },
        extra
      )
    end

    test "a Fusebox heartbeat stores the reading and stamps its own clock", %{
      conn: conn,
      project: project,
      server: server
    } do
      before = DateTime.utc_now()
      body = fusebox_hb(project, server, %{"app_probe" => "ok"})

      conn = conn |> authed() |> post(@path, body)
      assert %{"status" => "ok"} = json_response(conn, 200)

      {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
      assert replica.app_probe_status == "ok"
      # Stamped at ingestion, not sent — one clock (ours), not four host clocks.
      assert DateTime.compare(replica.app_probe_at, before) in [:gt, :eq]
    end

    test "an IN-VM heartbeat cannot attest to itself", %{
      conn: conn,
      project: project,
      server: server
    } do
      body = %{
        "project_slug" => project.slug,
        "server_name" => server.name,
        "vm_name" => "app@10.0.0.9",
        "health" => "ok",
        # No observed_version → in-VM sender. A guest claiming the host probed
        # it and found it alive would defeat the entire mechanism.
        "app_probe" => "ok"
      }

      conn = conn |> authed() |> post(@path, body)
      assert %{"status" => "ok"} = json_response(conn, 200)

      {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
      assert is_nil(replica.app_probe_status)
      assert is_nil(replica.app_probe_at)
    end

    test "an unrecognised status is ignored rather than stored", %{
      conn: conn,
      project: project,
      server: server
    } do
      body = fusebox_hb(project, server, %{"app_probe" => "definitely-fine-trust-me"})

      conn = conn |> authed() |> post(@path, body)
      assert %{"status" => "ok"} = json_response(conn, 200)

      {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
      assert is_nil(replica.app_probe_status)
    end

    test "omitting app_probe leaves a previously stored reading alone", %{
      conn: conn,
      project: project,
      server: server
    } do
      # fusebox OMITS the field once its own cached reading ages out. The stored
      # value must then simply get OLD (so the reconciler's recency bound stops
      # honouring it) rather than being cleared — and must not be clobbered by
      # the in-VM sender's interleaved heartbeats either.
      conn |> authed() |> post(@path, fusebox_hb(project, server, %{"app_probe" => "ok"}))
      {:ok, first} = ReplicaState.for_replica(project.id, server.id, authorize?: false)

      build_conn()
      |> authed()
      |> post(@path, fusebox_hb(project, server, %{}))

      {:ok, replica} = ReplicaState.for_replica(project.id, server.id, authorize?: false)
      assert replica.app_probe_status == "ok"
      assert DateTime.compare(replica.app_probe_at, first.app_probe_at) == :eq
    end
  end

  describe "B-1464: the reflected desired_version is PLACEMENT-aware (CP-04)" do
    alias OpsCenter.ControlPlane.CapabilityGrants
    alias OpsCenter.Domain.Placement
    alias OpsCenter.Domain.ProjectIntent

    defp create_intent(project, version) do
      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{project_id: project.id, desired_source_ref: "src-#{version}", desired_version: version},
        authorize?: false
      )
      |> Ash.create!()
    end

    defp pin_placement(project, server, name, pin) do
      Placement.create!(
        %{
          project_id: project.id,
          server_name: server.name,
          name: name,
          role: "worker",
          desired_version: pin,
          version_pinned: true
        },
        authorize?: false
      )
    end

    test "a pinned placement's heartbeat reflects ITS pin, not the project's global version", %{
      conn: conn,
      project: project,
      server: server
    } do
      create_intent(project, "global-version-sha")
      pin_placement(project, server, "worker", "pinned-version-sha")

      body = hb_body(project, server, %{"placement_name" => "worker"})
      conn = conn |> authed() |> post(@path, body)

      assert %{"status" => "ok", "desired_version" => "pinned-version-sha"} =
               json_response(conn, 200)
    end

    test "a heartbeat for the default seat reflects the project version (legacy behaviour unchanged)",
         %{
           conn: conn,
           project: project,
           server: server
         } do
      create_intent(project, "global-version-sha")
      # The pin lives on a DIFFERENT placement; the default seat must not see it.
      pin_placement(project, server, "worker", "pinned-version-sha")

      # The default seat exists and is UNPINNED (mirrors the intent).
      Placement.create!(
        %{project_id: project.id, server_name: server.name, name: "default", role: "web"},
        authorize?: false
      )

      conn = conn |> authed() |> post(@path, hb_body(project, server))

      assert %{"status" => "ok", "desired_version" => "global-version-sha"} =
               json_response(conn, 200)
    end

    test "a grant-authenticated heartbeat resolves via the grant's placement subject", %{
      conn: conn,
      project: project,
      server: server
    } do
      create_intent(project, "global-version-sha")
      pin_placement(project, server, "worker", "pinned-version-sha")

      {:ok, _grant, token} =
        CapabilityGrants.issue(:runtime_heartbeat,
          subject: "#{project.slug}@#{server.name}/placement:worker",
          slug: project.slug,
          server_name: server.name,
          placement_name: "worker",
          capabilities: [:heartbeat_write]
        )

      body = hb_body(project, server, %{"placement_name" => "worker"})
      conn = conn |> grant_authed(token) |> post(@path, body)

      assert %{"status" => "ok", "desired_version" => "pinned-version-sha"} =
               json_response(conn, 200)
    end
  end

  describe "grant authentication — B-1452 dual-read" do
    import ExUnit.CaptureLog

    alias OpsCenter.ControlPlane.CapabilityGrants
    alias OpsCenter.Domain.CapabilityGrant

    defp grant_authed(conn, token) do
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("content-type", "application/json")
    end

    defp issue_heartbeat_grant(opts) do
      {:ok, _grant, token} =
        CapabilityGrants.issue(
          :runtime_heartbeat,
          Keyword.merge([capabilities: [:heartbeat_write]], opts)
        )

      token
    end

    defp hb_body(project, server, extra \\ %{}) do
      Map.merge(
        %{
          "project_slug" => project.slug,
          "server_name" => server.name,
          "vm_name" => "grant-vm-1",
          "observed_version" => "deadbeef",
          "health" => "ok"
        },
        extra
      )
    end

    test "a grant scoped to (project, server) authenticates a matching heartbeat", %{
      conn: conn,
      project: project,
      server: server
    } do
      token =
        issue_heartbeat_grant(
          subject: "#{project.slug}@#{server.name}",
          slug: project.slug,
          server_name: server.name
        )

      conn = conn |> grant_authed(token) |> post(@path, hb_body(project, server))
      assert %{"status" => "ok"} = json_response(conn, 200)
    end

    test "a grant cannot attest to ANOTHER project's identity (cross-project spoof)", %{
      conn: conn,
      project: project,
      server: server
    } do
      token =
        issue_heartbeat_grant(
          subject: "other@#{server.name}",
          slug: "other-project",
          server_name: server.name
        )

      logs =
        capture_log(fn ->
          conn = conn |> grant_authed(token) |> post(@path, hb_body(project, server))
          assert json_response(conn, 403)
        end)

      refute project.id |> ReplicaState.for_project(authorize?: false) |> elem(1) |> Enum.any?()
      refute logs =~ token
    end

    test "a grant scoped to another server is rejected (host-field spoof)", %{
      conn: conn,
      project: project,
      server: server
    } do
      token =
        issue_heartbeat_grant(
          subject: "#{project.slug}@elsewhere",
          slug: project.slug,
          server_name: "server-elsewhere"
        )

      conn = conn |> grant_authed(token) |> post(@path, hb_body(project, server))
      assert json_response(conn, 403)
    end

    test "a placement-scoped grant must assert the same placement", %{
      conn: conn,
      project: project,
      server: server
    } do
      token =
        issue_heartbeat_grant(
          subject: "#{project.slug}@#{server.name}/placement:ingest",
          slug: project.slug,
          server_name: server.name,
          placement_name: "ingest"
        )

      matching = hb_body(project, server, %{"placement_name" => "ingest"})
      conn = conn |> grant_authed(token) |> post(@path, matching)
      assert %{"status" => "ok"} = json_response(conn, 200)

      # Same grant asserting the default placement is a subject mismatch.
      default = hb_body(project, server)
      conn = build_conn() |> grant_authed(token) |> post(@path, default)
      assert json_response(conn, 403)
    end

    test "a grant without the heartbeat capability is rejected on this endpoint", %{
      conn: conn,
      project: project,
      server: server
    } do
      {:ok, _grant, token} =
        CapabilityGrants.issue(:host_observation,
          subject: "fusebox/#{server.name}",
          server_name: server.name,
          capabilities: [:host_facts_write]
        )

      conn = conn |> grant_authed(token) |> post(@path, hb_body(project, server))
      assert json_response(conn, 403)
    end

    test "a revoked grant is rejected with 401", %{conn: conn, project: project, server: server} do
      {:ok, grant, token} =
        CapabilityGrants.issue(:runtime_heartbeat,
          subject: "#{project.slug}@#{server.name}",
          slug: project.slug,
          server_name: server.name,
          capabilities: [:heartbeat_write]
        )

      assert :ok = CapabilityGrants.revoke(grant)

      conn = conn |> grant_authed(token) |> post(@path, hb_body(project, server))
      assert json_response(conn, 401)
    end

    test "an expired grant is rejected with 401", %{conn: conn, project: project, server: server} do
      {:ok, _grant, token} =
        CapabilityGrants.issue(:runtime_heartbeat,
          subject: "#{project.slug}@#{server.name}",
          slug: project.slug,
          server_name: server.name,
          expires_at: DateTime.shift(DateTime.utc_now(), second: -1),
          capabilities: [:heartbeat_write]
        )

      conn = conn |> grant_authed(token) |> post(@path, hb_body(project, server))
      assert json_response(conn, 401)
    end

    test "a default-placement grant accepts the guest's explicit \"default\" (real pump shape)",
         %{
           conn: conn,
           project: project,
           server: server
         } do
      # Grants store the default seat as placement_name=nil; the in-VM pump
      # sends placement_name="default" when PLACEMENT_NAME is absent.
      token =
        issue_heartbeat_grant(
          subject: "#{project.slug}@#{server.name}",
          slug: project.slug,
          server_name: server.name
        )

      body = hb_body(project, server, %{"placement_name" => "default"})
      conn = conn |> grant_authed(token) |> post(@path, body)
      assert %{"status" => "ok"} = json_response(conn, 200)
    end

    test "the legacy shared bearer still authenticates (dual-read)", %{
      conn: conn,
      project: project,
      server: server
    } do
      # A grant exists for this subject, and the shared bearer — a DIFFERENT
      # credential — must keep working during the migration window.
      _token =
        issue_heartbeat_grant(
          subject: "#{project.slug}@#{server.name}",
          slug: project.slug,
          server_name: server.name
        )

      conn = conn |> authed() |> post(@path, hb_body(project, server))
      assert %{"status" => "ok"} = json_response(conn, 200)
    end

    test "a successful grant heartbeat stamps the audit fields", %{
      conn: conn,
      project: project,
      server: server
    } do
      token =
        issue_heartbeat_grant(
          subject: "#{project.slug}@#{server.name}",
          slug: project.slug,
          server_name: server.name
        )

      conn = conn |> grant_authed(token) |> post(@path, hb_body(project, server))
      assert %{"status" => "ok"} = json_response(conn, 200)

      hash = CapabilityGrants.hash_token(token)
      {:ok, row} = CapabilityGrant.get_by_token_hash(hash, authorize?: false)
      assert row.last_used_at
    end
  end

  describe "B-39: a host grant" do
    alias OpsCenter.ControlPlane.CapabilityGrants

    defp host_token(server_name) do
      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      {:ok, _} =
        CapabilityGrants.register_host_observation(
          server_name,
          CapabilityGrants.hash_token(token)
        )

      token
    end

    defp with_token(conn, token) do
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("content-type", "application/json")
    end

    test "heartbeats any project on its own server", %{
      conn: conn,
      project: project,
      server: server
    } do
      token = host_token(server.name)

      body = %{
        "project_slug" => project.slug,
        "server_name" => server.name,
        "vm_name" => "fusebox-pumped",
        "health" => "ok"
      }

      assert %{"status" => "ok"} =
               conn |> with_token(token) |> post(@path, body) |> json_response(200)
    end

    test "is refused for another server", %{conn: conn, project: project, server: server} do
      other = Factory.create!(:server, %{name: "hb-other-#{System.unique_integer([:positive])}"})
      token = host_token(other.name)

      body = %{
        "project_slug" => project.slug,
        "server_name" => server.name,
        "vm_name" => "fusebox-pumped",
        "health" => "ok"
      }

      resp = conn |> with_token(token) |> post(@path, body)
      assert resp.status in [401, 403]
    end
  end
end
