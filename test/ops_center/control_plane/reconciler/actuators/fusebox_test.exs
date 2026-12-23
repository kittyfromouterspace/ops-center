defmodule OpsCenter.ControlPlane.Reconciler.Actuators.FuseboxTest do
  # async: false because we mutate process-global app config (the
  # FirecrackerManager :fusebox_mgmt_ips map) to drive the node mapping.
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: FuseboxActuator
  alias OpsCenter.ControlPlane.Reconciler.Decision
  alias OpsCenter.ControlPlane.Secrets
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.VmBootToken
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.FirecrackerManager

  @moduletag :capture_log

  # B-977: a swap target hash. Only its first 12 chars matter — that is what
  # `predicted_vm_name/3` (and fusebox's `vm_name/3`) put in the VM name.
  @target "8ca525c45eb5deadbeef"

  describe "recreate_swap?/1 (B-057 sidecar serialization)" do
    test "true for a project with a sidecar_path (recreate: stop old before start new)" do
      assert FuseboxActuator.recreate_swap?(%{sidecar_path: "/var/lib/build_agent/cache.ext4"})
    end

    test "false for a project without a sidecar (default new-beside-old phased swap)" do
      refute FuseboxActuator.recreate_swap?(%{sidecar_path: nil})
      refute FuseboxActuator.recreate_swap?(%{sidecar_path: ""})
      refute FuseboxActuator.recreate_swap?(%{})
    end
  end

  describe "project_domains/1 (swap must carry the FULL domain set)" do
    test "includes additional domains, not just the primary (2026-07-11 example_app 503 regression)" do
      # The swap's haproxy_converge registers be_<slug> from these + prunes the
      # deriver's full-domain snippet, so dropping `domains` 503'd api./mta-sts.
      assert FuseboxActuator.project_domains(%{
               domain: "app.example.com",
               domains: ["api.app.example.com", "mta-sts.app.example.com"]
             }) == ["app.example.com", "api.app.example.com", "mta-sts.app.example.com"]
    end

    test "primary only when there are no additional domains" do
      assert FuseboxActuator.project_domains(%{domain: "blog.example.org", domains: []}) == [
               "blog.example.org"
             ]

      assert FuseboxActuator.project_domains(%{domain: "blog.example.org", domains: nil}) == [
               "blog.example.org"
             ]

      assert FuseboxActuator.project_domains(%{domain: "blog.example.org"}) == [
               "blog.example.org"
             ]
    end

    test "dedups and accepts a list primary domain" do
      assert FuseboxActuator.project_domains(%{domain: ["a.co", "b.co"], domains: ["b.co"]}) ==
               ["a.co", "b.co"]
    end

    test "empty when no domains at all" do
      assert FuseboxActuator.project_domains(%{domain: nil, domains: nil}) == []
      assert FuseboxActuator.project_domains(%{}) == []
    end
  end

  describe "artifact_kind_opts/1 (B-120 tarball artifacts)" do
    test "tarball artifact yields the tar.gz extension opt" do
      assert FuseboxActuator.artifact_kind_opts(%{artifact_kind: :tarball}) == [
               extension: "tar.gz"
             ]
    end

    test "image / legacy artifact yields no opts (byte-identical to pre-B-120)" do
      assert FuseboxActuator.artifact_kind_opts(%{artifact_kind: :image}) == []
      assert FuseboxActuator.artifact_kind_opts(%{}) == []
    end
  end

  setup do
    prev =
      Application.get_env(
        :ops_center,
        FirecrackerManager,
        []
      )

    # Configure the production-shaped mgmt-IP map so node resolution
    # actually works in tests. This is the same map the real production
    # config writes; tests don't usually have it.
    Application.put_env(
      :ops_center,
      FirecrackerManager,
      Keyword.put(prev, :fusebox_mgmt_ips, %{
        "server1" => "10.10.100.1",
        "server2" => "10.10.100.2"
      })
    )

    on_exit(fn ->
      Application.put_env(:ops_center, FirecrackerManager, prev)
    end)

    :ok
  end

  describe "resolve_node/1" do
    test "server1 maps to fusebox@10.10.100.1" do
      server = Factory.create!(:server, %{name: "server1"})

      assert {:ok, :"fusebox@10.10.100.1"} = FuseboxActuator.resolve_node(server)
    end

    test "server2 maps to fusebox@10.10.100.2" do
      server = Factory.create!(:server, %{name: "server2"})

      assert {:ok, :"fusebox@10.10.100.2"} = FuseboxActuator.resolve_node(server)
    end

    test "unconfigured server name returns {:error, :unknown_server}" do
      server = Factory.create!(:server, %{name: "ghost-server"})

      assert {:error, :unknown_server} = FuseboxActuator.resolve_node(server)
    end
  end

  describe "resolve_vm_ip/4 (B-463 fail-closed IP resolution)" do
    alias OpsCenter.Domain.NetworkPool

    test "returns the pool IP when a pool exists" do
      project = Factory.create!(:project, %{slug: "ip-pool-#{int()}", vm_ip: nil})
      server = Factory.create!(:server, %{name: "server4"})

      Factory.create!(:server_network_pool, %{
        project_id: project.id,
        server_id: server.id,
        base_ip: "172.20.4.16",
        prefix_len: 29,
        pool_size: 6
      })

      assert {:ok, ip} = FuseboxActuator.resolve_vm_ip(project, server, "art-abc", "default")
      assert ip in NetworkPool.pool_candidates("172.20.4.16", 6)
    end

    test "B-37: a server with no pool gets one on demand, and an address in its own /24" do
      # Shimbu 2026-12-23: server2 was added to target_servers after provisioning,
      # so no pool existed until the hourly backstop. The VM must not wait for it.
      project =
        Factory.create!(:project, %{
          slug: "ip-late-#{int()}",
          vm_ip: "172.20.1.21",
          target_servers: ["server1", "server2"]
        })

      server = Factory.create!(:server, %{name: "server2"})

      assert {:ok, ip} = FuseboxActuator.resolve_vm_ip(project, server, "art-abc", "default")
      assert String.starts_with?(ip, "172.20.2.")
      refute ip == "172.20.2.1"

      assert {:ok, pool} =
               OpsCenter.Domain.ServerNetworkPool.for_replica(project.id, server.id, authorize?: false)

      assert ip in NetworkPool.pool_candidates(pool.base_ip, pool.pool_size)
    end

    test "B-37: a static vm_ip from another server's /24 is never used: fail closed" do
      project = Factory.create!(:project, %{slug: "ip-foreign-#{int()}", vm_ip: "172.20.1.21"})
      server = Factory.create!(:server, %{name: "server2"})

      assert {:error, :no_ip} =
               FuseboxActuator.resolve_vm_ip(project, server, "art-abc", "default", ensure_pool: false)
    end

    test "B-37: the on-demand ensure runs outside the caller's (dispatch) transaction" do
      previous = Application.get_env(:ops_center, :boot_token_own_transaction)
      Application.put_env(:ops_center, :boot_token_own_transaction, true)
      on_exit(fn -> Application.put_env(:ops_center, :boot_token_own_transaction, previous) end)

      project = Factory.create!(:project, %{slug: "ip-own-txn-#{int()}", vm_ip: nil})
      server = Factory.create!(:server, %{name: "server4"})
      test_pid = self()

      ensure = fn ->
        send(test_pid, {:ensure_ran_in, self()})
        {:error, :stop_here}
      end

      OpsCenter.Repo.transaction(fn ->
        FuseboxActuator.resolve_vm_ip(project, server, "art-abc", "default", ensure_pool: ensure)
      end)

      assert_received {:ensure_ran_in, pid}
      refute pid == test_pid, "the ensure ran inside the caller's transaction (same process)"
    end

    for failure <- [
          {:error, :timeout},
          {:error, {:boot_token_insert, :killed}},
          {:error, "no free /28 block"}
        ] do
      test "B-37: an ensure that fails (#{inspect(failure)}) fails closed, never the static vm_ip" do
        # Same-subnet static vm_ip present: the old code would have used it.
        project = Factory.create!(:project, %{slug: "ip-ens-fail-#{int()}", vm_ip: "172.20.4.99"})
        server = Factory.create!(:server, %{name: "server4"})
        failure = unquote(Macro.escape(failure))

        assert {:error, :no_ip} =
                 FuseboxActuator.resolve_vm_ip(project, server, "art-abc", "default", ensure_pool: fn -> failure end)
      end
    end

    test "B-37: subnet check is strict about the address form" do
      server = Factory.create!(:server, %{name: "server4"})

      for bad <- ["172.20.4", "172.20.4.999", "not-an-ip", "172.20.40.9"] do
        project = Factory.create!(:project, %{slug: "ip-bad-#{int()}", vm_ip: bad})

        assert {:error, :no_ip} =
                 FuseboxActuator.resolve_vm_ip(project, server, "art-abc", "default", ensure_pool: false),
               "#{bad} was accepted as in server4's /24"
      end
    end

    test "falls back to a static vm_ip in the server's own /24 when no pool can be had" do
      project = Factory.create!(:project, %{slug: "ip-static-#{int()}", vm_ip: "172.20.4.99"})
      server = Factory.create!(:server, %{name: "server4"})

      assert {:ok, "172.20.4.99"} =
               FuseboxActuator.resolve_vm_ip(project, server, "art-abc", "default", ensure_pool: false)
    end

    test "fails closed with :no_ip when there is neither a pool nor a static vm_ip" do
      # The B-463 collision class: a reuse/dependent placement with vm_ip nil and
      # no pool row must NOT be handed ip: nil (→ Fusebox unreserved self-derive).
      project = Factory.create!(:project, %{slug: "ip-none-#{int()}", vm_ip: nil})
      server = Factory.create!(:server, %{name: "server4"})

      assert {:error, :no_ip} =
               FuseboxActuator.resolve_vm_ip(project, server, "art-abc", "default", ensure_pool: false)
    end
  end

  describe "apply_version pre-flight" do
    test "refuses with :artifact_not_present when target server missing from artifact" do
      project = Factory.create!(:project, %{slug: "preflight-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      ctx = build_ctx(project, server, artifact_status: :ready, present_on_servers: ["server2"])

      assert {:error, :artifact_not_present} = FuseboxActuator.apply_version(ctx)
    end

    test "refuses with :artifact_not_ready when artifact status != :ready" do
      project = Factory.create!(:project, %{slug: "preflight-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      ctx =
        build_ctx(project, server, artifact_status: :building, present_on_servers: ["server1"])

      assert {:error, :artifact_not_ready} = FuseboxActuator.apply_version(ctx)
    end

    test "refuses with :artifact_not_ready when artifact status is :failed" do
      project = Factory.create!(:project, %{slug: "preflight-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      ctx = build_ctx(project, server, artifact_status: :failed, present_on_servers: ["server1"])

      assert {:error, :artifact_not_ready} = FuseboxActuator.apply_version(ctx)
    end

    test "refuses with :artifact_not_present when present_on_servers is empty" do
      project = Factory.create!(:project, %{slug: "preflight-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      ctx = build_ctx(project, server, artifact_status: :ready, present_on_servers: [])

      assert {:error, :artifact_not_present} = FuseboxActuator.apply_version(ctx)
    end

    test "refuses with :node_unreachable when the Fusebox node is down" do
      project = Factory.create!(:project, %{slug: "preflight-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      # All pre-flight gates pass; ping fails because there is no real
      # fusebox@10.10.100.1 node running locally.
      ctx = build_ctx(project, server, artifact_status: :ready, present_on_servers: ["server1"])

      assert {:error, :node_unreachable} = FuseboxActuator.apply_version(ctx)
    end

    test "refuses with :unknown_server when no mgmt IP is configured for the server" do
      project = Factory.create!(:project, %{slug: "preflight-#{int()}"})
      server = Factory.create!(:server, %{name: "no-such-server"})

      ctx =
        build_ctx(project, server,
          artifact_status: :ready,
          present_on_servers: ["no-such-server"]
        )

      assert {:error, :unknown_server} = FuseboxActuator.apply_version(ctx)
    end
  end

  describe "heal_if_artifact_missing/3 (B-110 #2 self-heal)" do
    alias OpsCenter.Domain.BuildArtifact

    test "strips the server from present_on_servers on :artifact_not_on_disk" do
      project = Factory.create!(:project, %{slug: "heal-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      {:ok, artifact} =
        BuildArtifact
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            artifact_hash: "heal#{int()}",
            status: :ready,
            present_on_servers: ["server1", "server2"]
          },
          authorize?: false
        )
        |> Ash.create(authorize?: false)

      # The DB lied (said present on server1); fusebox reports it missing.
      result = {:error, :artifact_not_on_disk}
      assert ^result = FuseboxActuator.heal_if_artifact_missing(result, artifact, server)

      {:ok, reloaded} =
        BuildArtifact.for_hash(project.id, artifact.artifact_hash, authorize?: false)

      # server1 stripped → next tick's pre-flight dispatches distribution.
      assert reloaded.present_on_servers == ["server2"]
    end

    test "passes through and does not touch the row on a non-missing result" do
      project = Factory.create!(:project, %{slug: "heal-ok-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      {:ok, artifact} =
        BuildArtifact
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            artifact_hash: "noheal#{int()}",
            status: :ready,
            present_on_servers: ["server1", "server2"]
          },
          authorize?: false
        )
        |> Ash.create(authorize?: false)

      assert :ok = FuseboxActuator.heal_if_artifact_missing(:ok, artifact, server)

      {:ok, reloaded} =
        BuildArtifact.for_hash(project.id, artifact.artifact_hash, authorize?: false)

      assert Enum.sort(reloaded.present_on_servers) == ["server1", "server2"]
    end
  end

  describe "with_reuse_presence/2 (B-200) — a reuse dependent inherits the source's presence" do
    # example_app_ingest rides example_app's artifact via `artifact_source_slug`. Its
    # own mirror BuildArtifact row's `present_on_servers` lags the source (the
    # source only grows its presence after distribution), so the mirror is empty
    # while the tarball physically lives — and Fusebox auto-links it (B-200 leaf) —
    # under the source slug. The pre-flight must treat the dependent as present
    # wherever the SOURCE is, or it false-fails `:artifact_not_present` and the
    # B-110 self-heal strips the row into a tight swap loop (2026-06-14 strand).

    test "passes the presence gate when the source is present though the mirror row is empty" do
      hash = "reuse#{int()}"
      source = source_artifact!("reuse-src-#{int()}", hash, ["server1"])

      dependent =
        Factory.create!(:project, %{
          slug: "reuse-dep-#{int()}",
          artifact_source_slug: source.slug
        })

      server = Factory.create!(:server, %{name: "server1"})

      ctx = build_ctx(dependent, server, artifact_status: :ready, present_on_servers: [])
      ctx = put_in(ctx.artifact[:artifact_hash], hash)

      # Without B-200 the empty mirror row fails `:artifact_not_present`; with the
      # source's presence inherited, the gate passes and we reach node-reachability.
      assert {:error, :node_unreachable} = FuseboxActuator.apply_version(ctx)
    end

    test "still fails :artifact_not_present when neither the mirror nor the source is present" do
      hash = "reuse#{int()}"
      source = source_artifact!("reuse-src-#{int()}", hash, [])

      dependent =
        Factory.create!(:project, %{
          slug: "reuse-dep-#{int()}",
          artifact_source_slug: source.slug
        })

      server = Factory.create!(:server, %{name: "server1"})

      ctx = build_ctx(dependent, server, artifact_status: :ready, present_on_servers: [])
      ctx = put_in(ctx.artifact[:artifact_hash], hash)

      assert {:error, :artifact_not_present} = FuseboxActuator.apply_version(ctx)
    end

    test "non-reuse project (no artifact_source_slug) is unaffected — empty presence still fails" do
      project = Factory.create!(:project, %{slug: "noreuse-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      ctx = build_ctx(project, server, artifact_status: :ready, present_on_servers: [])

      assert {:error, :artifact_not_present} = FuseboxActuator.apply_version(ctx)
    end
  end

  # B-977 — the gate that lied. On 2026-08-07 `swap_wait_haproxy` reported
  # outcome=ok for ops_center/server5 at 10:02:50; the converge RPC DID run and
  # fusebox DID answer `:ok` ("HAProxy service registered via Runtime API"), but
  # server5's `be_ops_center` never came to serve the new VM. `swap_reap_old`,
  # which is built to trust this gate, stopped the old VM 40s later and left the
  # backend pointing at a dead address for 17 minutes.
  #
  # So the property under test is NOT "does a converge succeed" — it is "can this
  # gate ever say ok for an edge that is not serving the new address". Every test
  # below is a way for it to be wrong.
  describe "B-977 serving_verdict/2 — HAProxy truth, judged on the ADDRESS" do
    test "UP at the expected address passes" do
      servers = [
        %{name: "s4", addr: "172.20.4.20", port: 4000, state: :up},
        %{name: "s5", addr: "172.20.5.21", port: 4000, state: :up}
      ]

      assert :ok = FuseboxActuator.serving_verdict("172.20.5.21", servers)
    end

    test "the 2026-08-07 shape: this host's slot is UP, but at the OUTGOING VM's address" do
      # Both slots present, both UP, backend looks perfectly healthy — and the
      # address HAProxy holds for s5 is the VM `swap_reap_old` is about to stop.
      # A label/state-only check (what B-359's haproxy_up_servers/1 returns)
      # certifies this. The address check is the whole fix.
      servers = [
        %{name: "s4", addr: "172.20.4.20", port: 4000, state: :up},
        %{name: "s5", addr: "172.20.5.11", port: 4000, state: :up}
      ]

      assert {:error, {:haproxy_not_serving_new_address, %{expected: "172.20.5.21"}}} =
               FuseboxActuator.serving_verdict("172.20.5.21", servers)
    end

    test "present at the new address but not UP does not pass (down / maint / drain)" do
      for state <- [:down, :maint, :drain] do
        servers = [%{name: "s5", addr: "172.20.5.21", port: 4000, state: state}]

        assert {:error, {:haproxy_not_serving_new_address, _}} =
                 FuseboxActuator.serving_verdict("172.20.5.21", servers)
      end
    end

    test "an empty backend does not pass" do
      assert {:error, {:haproxy_not_serving_new_address, _}} =
               FuseboxActuator.serving_verdict("172.20.5.21", [])
    end

    test "a non-list server table does not pass" do
      assert {:error, {:haproxy_not_serving_new_address, _}} =
               FuseboxActuator.serving_verdict("172.20.5.21", :garbage)
    end
  end

  describe "B-977 verify_haproxy_swing/5 — the gate cannot pass on work it did not observe" do
    setup do
      # Zero budget → exactly one HAProxy read, no sleeping in the suite.
      Application.put_env(:ops_center, :swap_haproxy_verify_budget_ms, 0)

      on_exit(fn ->
        Application.delete_env(:ops_center, :swap_haproxy_verify_budget_ms)
        Application.delete_env(:ops_center, :swap_haproxy_verify_mode)
        Application.delete_env(:ops_center, :swap_vm_ip_override)
        Application.delete_env(:ops_center, :haproxy_backend_servers_override)
      end)

      project = Factory.create!(:project, %{slug: "verify-#{int()}"})
      server = Factory.create!(:server, %{name: "server5"})

      # `predicted_vm_name/3` — the same name fusebox derives for the target.
      vm_name = String.replace(project.slug, "_", "-") <> "-" <> String.slice(@target, 0, 12)

      %{project: project, server: server, vm_name: vm_name}
    end

    test "passes when the backend is UP at the new VM's address", ctx do
      expect_ip(ctx.vm_name, "172.20.5.21")
      backend(ctx.project.slug, [%{name: "s5", addr: "172.20.5.21", port: 4000, state: :up}])

      assert :ok =
               FuseboxActuator.verify_haproxy_swing(
                 :"fusebox@10.10.100.5",
                 ctx.project,
                 ctx.server,
                 @target,
                 "default"
               )
    end

    test "FAILS when the backend still holds the old address (the incident)", ctx do
      expect_ip(ctx.vm_name, "172.20.5.21")
      backend(ctx.project.slug, [%{name: "s5", addr: "172.20.5.11", port: 4000, state: :up}])

      assert {:error, {:haproxy_not_serving_new_address, _}} =
               FuseboxActuator.verify_haproxy_swing(
                 :"fusebox@10.10.100.5",
                 ctx.project,
                 ctx.server,
                 @target,
                 "default"
               )
    end

    test "FAILS when HAProxy cannot be read — 'I could not look' is not 'it is serving'", ctx do
      expect_ip(ctx.vm_name, "172.20.5.21")
      backend(ctx.project.slug, {:error, :socket_unavailable})

      assert {:error, {:haproxy_unreadable, :socket_unavailable}} =
               FuseboxActuator.verify_haproxy_swing(
                 :"fusebox@10.10.100.5",
                 ctx.project,
                 ctx.server,
                 @target,
                 "default"
               )
    end

    test "FAILS when the target VM's address is unknown", ctx do
      Application.put_env(:ops_center, :swap_vm_ip_override, %{})
      backend(ctx.project.slug, [%{name: "s5", addr: "172.20.5.21", port: 4000, state: :up}])

      assert {:error, {:vm_ip_unknown, _}} =
               FuseboxActuator.verify_haproxy_swing(
                 :"fusebox@10.10.100.5",
                 ctx.project,
                 ctx.server,
                 @target,
                 "default"
               )
    end

    test "FAILS when there is no target version to verify against", ctx do
      expect_ip(ctx.vm_name, "172.20.5.21")
      backend(ctx.project.slug, [%{name: "s5", addr: "172.20.5.21", port: 4000, state: :up}])

      assert {:error, {:vm_ip_unknown, :no_target_version}} =
               FuseboxActuator.verify_haproxy_swing(
                 :"fusebox@10.10.100.5",
                 ctx.project,
                 ctx.server,
                 nil,
                 "default"
               )
    end

    test "the :observe off-switch advances anyway (pre-B-977 behaviour, opt-in)", ctx do
      Application.put_env(:ops_center, :swap_haproxy_verify_mode, :observe)
      expect_ip(ctx.vm_name, "172.20.5.21")
      backend(ctx.project.slug, [%{name: "s5", addr: "172.20.5.11", port: 4000, state: :up}])

      assert :ok =
               FuseboxActuator.verify_haproxy_swing(
                 :"fusebox@10.10.100.5",
                 ctx.project,
                 ctx.server,
                 @target,
                 "default"
               )
    end

    test "the mode defaults to :enforce — the gate is on without configuration" do
      Application.delete_env(:ops_center, :swap_haproxy_verify_mode)
      assert FuseboxActuator.swap_haproxy_verify_mode() == :enforce

      # Anything that is not exactly :observe is :enforce (a typo must not
      # silently disable the gate).
      Application.put_env(:ops_center, :swap_haproxy_verify_mode, :observed)
      assert FuseboxActuator.swap_haproxy_verify_mode() == :enforce
    end
  end

  describe "swap verify for a replica on a host without HAProxy (coding_agent/server7, 2026-10-04)" do
    setup do
      Application.put_env(:ops_center, :swap_haproxy_verify_budget_ms, 0)

      on_exit(fn ->
        Application.delete_env(:ops_center, :swap_haproxy_verify_budget_ms)
        Application.delete_env(:ops_center, :swap_haproxy_verify_mode)
        Application.delete_env(:ops_center, :swap_vm_ip_override)
        Application.delete_env(:ops_center, :haproxy_backend_servers_override)
      end)

      project = Factory.create!(:project, %{slug: "edgeverify-#{int()}"})
      server = Factory.create!(:server, %{name: "server7"})
      vm_name = String.replace(project.slug, "_", "-") <> "-" <> String.slice(@target, 0, 12)
      edges = [{"server4", :"fusebox@10.10.100.4"}, {"server5", :"fusebox@10.10.100.5"}]

      %{project: project, server: server, vm_name: vm_name, edges: edges}
    end

    test "only a host that declares capabilities without haproxy_serve is HAProxy-less" do
      assert FuseboxActuator.haproxy_less_host?(%{
               metadata: %{"capabilities" => ["firecracker", "fusebox"]}
             })

      refute FuseboxActuator.haproxy_less_host?(%{
               metadata: %{"capabilities" => ["fusebox", "haproxy_serve"]}
             })

      # No capability data is not a declaration — keep the local (edge) path.
      refute FuseboxActuator.haproxy_less_host?(%{metadata: %{}})
      refute FuseboxActuator.haproxy_less_host?(%{metadata: nil})
    end

    test "passes when every edge serves the new VM's address", ctx do
      expect_ip(ctx.vm_name, "172.20.7.21")

      backend(ctx.project.slug, [
        %{name: "s5", addr: "172.20.5.85", port: 4000, state: :up},
        %{name: "s7", addr: "172.20.7.21", port: 4000, state: :up}
      ])

      assert :ok =
               FuseboxActuator.verify_swing_on_edges(
                 :"fusebox@10.10.100.7",
                 ctx.edges,
                 ctx.project,
                 ctx.server,
                 @target,
                 "default"
               )
    end

    test "fails, naming the edges, while they still hold the old address", ctx do
      expect_ip(ctx.vm_name, "172.20.7.21")
      backend(ctx.project.slug, [%{name: "s7", addr: "172.20.7.17", port: 4000, state: :up}])

      assert {:error, {:edges_not_serving_new_address, failed}} =
               FuseboxActuator.verify_swing_on_edges(
                 :"fusebox@10.10.100.7",
                 ctx.edges,
                 ctx.project,
                 ctx.server,
                 @target,
                 "default"
               )

      assert Enum.map(failed, &elem(&1, 0)) == ["server4", "server5"]
    end

    test "an unknown new-VM address is not a pass", ctx do
      Application.put_env(:ops_center, :swap_vm_ip_override, %{})

      assert {:error, {:vm_ip_unknown, _}} =
               FuseboxActuator.verify_swing_on_edges(
                 :"fusebox@10.10.100.7",
                 ctx.edges,
                 ctx.project,
                 ctx.server,
                 @target,
                 "default"
               )
    end
  end

  describe "B-977 swap_haproxy_converge/1 — a converge that never ran cannot report ok" do
    test "an unreachable Fusebox node fails the gate rather than certifying it" do
      project = Factory.create!(:project, %{slug: "converge-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      ctx =
        project
        |> build_ctx(server, [])
        |> Map.put(:placement_name, "default")

      assert {:error, :node_unreachable} = FuseboxActuator.swap_haproxy_converge(ctx)
    end

    test "an unknown server (no mgmt IP → no RPC possible) fails the gate" do
      project = Factory.create!(:project, %{slug: "converge-#{int()}"})
      server = Factory.create!(:server, %{name: "no-such-server"})

      ctx =
        project
        |> build_ctx(server, [])
        |> Map.put(:placement_name, "default")

      assert {:error, :unknown_server} = FuseboxActuator.swap_haproxy_converge(ctx)
    end
  end

  describe "apply_config pre-flight" do
    test "refuses with :node_unreachable when the Fusebox node is down" do
      project = Factory.create!(:project, %{slug: "preflight-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      ctx = build_ctx(project, server, artifact_status: :ready, present_on_servers: ["server1"])

      assert {:error, :node_unreachable} = FuseboxActuator.apply_config(ctx)
    end

    test "refuses with :unknown_server when no mgmt IP is configured for the server" do
      project = Factory.create!(:project, %{slug: "preflight-#{int()}"})
      server = Factory.create!(:server, %{name: "no-such-server"})

      ctx =
        build_ctx(project, server,
          artifact_status: :ready,
          present_on_servers: ["no-such-server"]
        )

      assert {:error, :unknown_server} = FuseboxActuator.apply_config(ctx)
    end

    test "a failed reseal fails apply_config before any RPC (B-34)" do
      project = Factory.create!(:project, %{slug: "reseal-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})
      ctx = build_ctx(project, server, artifact_status: :ready, present_on_servers: ["server1"])
      version = ctx.intent.desired_version

      {:ok, %{token: token, token_row: row}} =
        Secrets.issue_boot_token(
          project,
          "server1",
          version,
          "#{project.slug}-vm",
          ttl_seconds: 60
        )

      {:ok, _} = Secrets.consume_token(token, "10.0.0.1")
      {:ok, row} = Ash.get(VmBootToken, row.id, authorize?: false)

      {:ok, _} =
        VmBootToken.reseal(row, %{sealed_bundle: "corrupt"}, authorize?: false)

      # Not :node_unreachable: the reseal is checked first, so a VM is never
      # restarted onto a bundle that could not be refreshed.
      assert {:error, {:reseal_failed, _}} = FuseboxActuator.apply_config(ctx)
    end

    test "does not require an artifact (apply_config is env-only)" do
      project = Factory.create!(:project, %{slug: "preflight-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      # Artifact intentionally missing — apply_config must not gate on it.
      ctx =
        build_ctx(project, server, artifact: nil, artifact_status: nil, present_on_servers: nil)

      # Pre-flight should fail at node-reachability, not artifact checks.
      assert {:error, :node_unreachable} = FuseboxActuator.apply_config(ctx)
    end
  end

  ## What is NOT tested
  #
  # The success path of the RPC itself is unverifiable from this repo:
  #
  #   * `Fusebox.ControlPlane.apply_version/4` and `.apply_config/3`
  #     don't exist yet — they're the parallel-track work in the
  #     `fusebox/` repo.
  #   * No Fusebox node is running on the test host, so `Node.ping/1`
  #     to `fusebox@10.10.100.1` always returns `:pang`.
  #
  # Once the Fusebox-side implementation lands, an end-to-end test will
  # spin up a fake `:fusebox_test@127.0.0.1` node, register a stub
  # `Fusebox.ControlPlane` module on it, point :fusebox_mgmt_ips at
  # 127.0.0.1, and assert the call shape + return mapping. That belongs
  # in an integration suite (potentially in `fusebox/`'s repo) rather
  # than here.
  #
  # Translation of `{:badrpc, _}` shapes via the shared `rpc_call/5`
  # helper (apply_version, apply_config) is covered by reading the source
  # — it is a single case-on-result pattern.
  #
  # `swap_haproxy_converge` uses its OWN inline `:rpc.call` with a custom
  # pattern (including a `{:badrpc, {:EXIT, {:undef, _}}}` fallback for
  # when Fusebox hasn't shipped haproxy_converge yet). That path is NOT
  # covered here because it needs a live peer node. A production bug
  # (2026-05-25) showed the original fallback matched `{:badrpc, :undef}`
  # instead of the correct `{:badrpc, {:EXIT, {:undef, _}}}` — see the
  # integration test in `test/integration/actuators/` for the peer-node
  # coverage plan.

  ## Helpers

  # B-200: a source project (e.g. example_app) with a :ready artifact present on the
  # given servers. The reuse dependent rides this row's presence.
  defp source_artifact!(slug, hash, present_on) do
    alias OpsCenter.Domain.BuildArtifact

    source = Factory.create!(:project, %{slug: slug})

    {:ok, _} =
      BuildArtifact
      |> Ash.Changeset.for_create(
        :create,
        %{
          project_id: source.id,
          artifact_hash: hash,
          status: :ready,
          present_on_servers: present_on
        },
        authorize?: false
      )
      |> Ash.create(authorize?: false)

    source
  end

  defp build_ctx(project, server, opts) do
    artifact_status = Keyword.get(opts, :artifact_status, :ready)
    present_on_servers = Keyword.get(opts, :present_on_servers, [server.name])

    artifact =
      case Keyword.get(opts, :artifact, :build) do
        nil -> nil
        :build -> %{status: artifact_status, present_on_servers: present_on_servers}
      end

    intent =
      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_version: "art-#{int()}",
          replica_servers: [server.name]
        },
        authorize?: false
      )
      |> Ash.create!()

    decision = %Decision{
      decision: :apply_version,
      reason: "test",
      desired_version: intent.desired_version,
      desired_config_hash: "cfg-abc"
    }

    %{
      project: project,
      server: server,
      intent: intent,
      replica: nil,
      artifact: artifact,
      decision: decision
    }
  end

  defp int, do: System.unique_integer([:positive])

  # B-977 test seams — stand in for the two host-truth RPCs
  # (`Fusebox.VM.ip/1`, `Fusebox.HAProxyRuntime.list_servers/1`) so the
  # verification logic is exercisable without a live fusebox node.
  defp expect_ip(vm_name, ip), do: Application.put_env(:ops_center, :swap_vm_ip_override, %{vm_name => ip})

  defp backend(slug, servers_or_error),
    do: Application.put_env(:ops_center, :haproxy_backend_servers_override, %{slug => servers_or_error})

  describe "cluster_opts/4 (B-5167)" do
    test "a BEAM project with a network_id gets its bridge" do
      project = %{
        network_id: 2,
        slug: "app",
        cluster_bridge_name: nil,
        stack: :phoenix,
        use_cluster_ip: false
      }

      opts = FuseboxActuator.cluster_opts(project, "server1", "abc123", "default")
      assert Keyword.get(opts, :cluster_bridge) == "br-app"
    end

    test "no bridge and no cluster IP for a project that does not use the overlay" do
      project = %{
        network_id: 2,
        slug: "space",
        cluster_bridge_name: nil,
        stack: :laravel,
        use_cluster_ip: false
      }

      assert FuseboxActuator.cluster_opts(project, "server1", "abc123", "default") == []
    end

    test "a project without a network_id gets neither" do
      project = %{
        network_id: nil,
        slug: "app",
        cluster_bridge_name: nil,
        stack: :phoenix,
        use_cluster_ip: false
      }

      assert FuseboxActuator.cluster_opts(project, "server1", "abc123", "default") == []
    end
  end
end
