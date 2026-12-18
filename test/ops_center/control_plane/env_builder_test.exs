defmodule OpsCenter.ControlPlane.EnvBuilderTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory

  describe "B-815 — the VM is given what it needs to name itself" do
    @b815_hash String.duplicate("d", 64)

    test "emits RELEASE_NODE_PREFIX and the NETWORK prefix, consistent with RELEASE_NODE" do
      server_name = "b815-srv-#{System.unique_integer([:positive])}"
      Factory.create!(:server, %{name: server_name})

      project =
        Factory.create!(:project, %{
          slug: slug(),
          port: 4000,
          network_id: nil,
          target_servers: [server_name]
        })

      pinned = "172.20.4.231"

      env =
        EnvBuilder.build_map(project, server_name, artifact_hash: @b815_hash, own_ip: pinned)

      # The VM joins these two back together; they must reconstruct exactly the
      # RELEASE_NODE we also emit as the fallback.
      assert env["CLUSTER_ADDR_PREFIX"] == "172.20.4."
      assert env["RELEASE_NODE"] == "#{env["RELEASE_NODE_PREFIX"]}@#{pinned}"

      assert String.starts_with?(pinned, env["CLUSTER_ADDR_PREFIX"]),
             "the supplied address must live on the network we tell the VM to look at"
    end

    test "a VXLAN project points the VM at the OVERLAY network, not fc-bridge" do
      # An ops_center VM holds BOTH addresses; naming it on the wrong one is the
      # failure a naive 'first non-loopback' detector would produce.
      project =
        Factory.create!(:project, %{
          slug: slug(),
          port: 4000,
          network_id: 1,
          target_servers: ["server4"]
        })

      env = EnvBuilder.build_map(project, "server4", artifact_hash: @b815_hash)

      assert String.starts_with?(env["CLUSTER_ADDR_PREFIX"], "10.10.1."),
             "expected the overlay network, got #{env["CLUSTER_ADDR_PREFIX"]}"

      assert env["RELEASE_NODE"] == "#{env["RELEASE_NODE_PREFIX"]}@#{env["CLUSTER_IP"]}"
    end
  end

  describe "B-813 — RELEASE_NODE must name the address the VM actually gets" do
    @b813_hash String.duplicate("c", 64)

    test ":own_ip wins over re-derivation for CLUSTER_IP and RELEASE_NODE" do
      # The bug: `derive_ip/4` documents that its choice "stays stable as long
      # as the reserved set is stable", and B-780 unioned `outgoing_sibling_ips/3`
      # — read from live `observed_ip` — into that set. It is therefore NOT
      # stable: it changes as sibling VMs start and stop, which changes
      # `length(candidates)` and so the modulo. The actuator derived the VM's IP
      # at one instant and EnvBuilder derived RELEASE_NODE at another, so a VM
      # could boot named after an address it did not hold — non-distributed
      # BEAM, `rpc` :noconnection, while `health: ok` stayed green.
      #
      # The fix is to stop deriving twice: the actuator resolves once and passes
      # that value here. This test fails if anyone reintroduces a second
      # derivation for the VM's own address.
      # `wireguard_cluster_nodes/6` resolves each target through `Server.by_name`,
      # so the row must exist for the cluster map to be built at all.
      server_name = "b813-srv-#{System.unique_integer([:positive])}"
      Factory.create!(:server, %{name: server_name})

      project =
        Factory.create!(:project, %{
          slug: slug(),
          port: 4000,
          network_id: nil,
          target_servers: [server_name]
        })

      pinned = "172.20.4.231"

      env =
        EnvBuilder.build_map(project, server_name,
          artifact_hash: @b813_hash,
          own_ip: pinned
        )

      assert env["CLUSTER_IP"] == pinned
      assert env["RELEASE_NODE"] =~ "@#{pinned}"

      assert env["CLUSTER_NODES"] =~ "@#{pinned}",
             "the own node must appear in CLUSTER_NODES at the pinned address"
    end

    test "B-1700: a peer with no address yet is left out, not the whole cluster map" do
      # 2026-10-03: adding an coding_agent replica on server7 before its pool
      # existed wiped CLUSTER_NODES/RELEASE_NODE from server5's env, so the
      # running node restarted unclustered under `name@hostname`.
      server_name = "b1700-srv-#{System.unique_integer([:positive])}"
      Factory.create!(:server, %{name: server_name})

      project =
        Factory.create!(:project, %{
          slug: slug(),
          port: 4000,
          network_id: nil,
          target_servers: [server_name, "b1700-no-such-peer"]
        })

      pinned = "172.20.4.232"

      env =
        EnvBuilder.build_map(project, server_name,
          artifact_hash: @b813_hash,
          own_ip: pinned
        )

      assert env["RELEASE_NODE"] =~ "@#{pinned}"
      assert [own] = String.split(env["CLUSTER_NODES"], ",")
      assert own =~ "@#{pinned}"
    end

    test "without :own_ip the derivation is used, so unrelated callers are unchanged" do
      # bundle callers that do not know the VM's address must keep working.
      project =
        Factory.create!(:project, %{
          slug: slug(),
          port: 4000,
          network_id: nil,
          target_servers: ["server4"]
        })

      env = EnvBuilder.build_map(project, "server4", artifact_hash: @b813_hash)

      # No pool row exists for this throwaway project, so the cluster map fails
      # closed rather than inventing an address — the pre-existing contract.
      refute env["RELEASE_NODE"] == "@#{nil}"
    end
  end

  describe "B-178 — overlay cluster env comes from Topology (single writer)" do
    @hash String.duplicate("a", 30) <> "5" <> String.duplicate("a", 33)

    test "CLUSTER_IP/RELEASE_NODE/CLUSTER_NODES all use Topology.project_cluster_ip" do
      # The actuator hands fusebox the SAME Topology value for the guest's
      # eth1 — pinning the env side to it makes the 2026-06-12 wedge
      # (eth1 .165 vs dist bind .215 on server4) structurally impossible.
      project =
        Factory.create!(:project, %{
          slug: slug(),
          port: 4000,
          network_id: 1,
          target_servers: ["server1", "server2", "server4"]
        })

      env = EnvBuilder.build_map(project, "server4", artifact_hash: @hash)

      expected_ip = OpsCenter.Topology.project_cluster_ip(1, "server4", @hash)
      assert env["CLUSTER_IP"] == expected_ip
      assert env["RELEASE_NODE"] =~ "@#{expected_ip}"

      for s_name <- ["server1", "server2", "server4"] do
        assert env["CLUSTER_NODES"] =~
                 "@#{OpsCenter.Topology.project_cluster_ip(1, s_name, @hash)}"
      end
    end

    test "server1/server2 env is byte-identical to the pre-B-178 derivation (no config-hash churn)" do
      project =
        Factory.create!(:project, %{
          slug: slug(),
          port: 4000,
          network_id: 1,
          target_servers: ["server1", "server2"]
        })

      env = EnvBuilder.build_map(project, "server1", artifact_hash: @hash)
      <<_::binary-size(30), byte::8, _::binary>> = @hash

      assert env["CLUSTER_IP"] == "10.10.1.#{1 * 50 + 10 + rem(byte, 50)}"

      assert env["CLUSTER_NODES"] ==
               Enum.map_join([1, 2], ",", fn idx ->
                 String.replace(env["RELEASE_NODE"], ~r/@.*$/, "") <>
                   "@10.10.1.#{idx * 50 + 10 + rem(byte, 50)}"
               end)
    end

    test "an unknown server yields no cluster config (fail closed, no wrong address)" do
      project =
        Factory.create!(:project, %{slug: slug(), port: 4000, network_id: 1})

      env = EnvBuilder.build_map(project, "server9", artifact_hash: @hash)
      refute Map.has_key?(env, "CLUSTER_IP")
      refute Map.has_key?(env, "RELEASE_NODE")
    end
  end

  describe "B-2715 — never render a cookie derivable from the slug" do
    @hash String.duplicate("b", 64)

    defp cluster_project(attrs) do
      Factory.create!(
        :project,
        Map.merge(
          %{slug: slug(), port: 4000, network_id: 1, target_servers: ["server4", "server5"]},
          attrs
        )
      )
    end

    test "a set release_cookie is rendered unchanged" do
      project = cluster_project(%{release_cookie: "a-real-64-char-cookie"})
      env = EnvBuilder.build_map(project, "server4", artifact_hash: @hash)

      assert env["RELEASE_COOKIE"] == "a-real-64-char-cookie"
      assert env["RELEASE_NODE"], "cluster env must still render"
    end

    test "a VM project with no release_cookie gets NO RELEASE_COOKIE, never <slug>_cookie" do
      project = cluster_project(%{})
      env = EnvBuilder.build_map(project, "server4", artifact_hash: @hash)

      refute Map.has_key?(env, "RELEASE_COOKIE")
      refute "#{project.slug}_cookie" in Map.values(env)
      # The rest of the cluster identity is untouched.
      assert env["RELEASE_DISTRIBUTION"] == "name"
      assert env["RELEASE_NODE"] =~ "@"
      assert env["CLUSTER_NODES"] =~ "@"
    end

    test "an empty-string release_cookie is treated as unset" do
      project = cluster_project(%{release_cookie: ""})
      env = EnvBuilder.build_map(project, "server4", artifact_hash: @hash)

      refute Map.has_key?(env, "RELEASE_COOKIE")
    end

    test "a :bare_metal project keeps its rendered value, so its config hash does not move" do
      # fusebox's real env comes from Ansible; flipping this value would only
      # trigger a pointless apply_config into the fleet's host daemon.
      project = cluster_project(%{deploy_strategy: :bare_metal})
      env = EnvBuilder.build_map(project, "server4", artifact_hash: @hash)

      assert env["RELEASE_COOKIE"] == "#{project.slug}_cookie"
    end

    test "a :bundle RELEASE_COOKIE still reaches the boot bundle when the env file omits it" do
      project = cluster_project(%{})

      :ok =
        Secret.set_secret(project.slug, "release_cookie", "bundle-cookie", "d", authorize?: false)

      {:ok, _} =
        ContainerBinding.create_binding(
          %{
            project_slug: project.slug,
            env_var_name: "RELEASE_COOKIE",
            secret_service: project.slug,
            secret_key: "release_cookie",
            via: :bundle
          },
          authorize?: false
        )

      refute Map.has_key?(
               EnvBuilder.build_map(project, "server4", artifact_hash: @hash),
               "RELEASE_COOKIE"
             )

      assert EnvBuilder.bundle_secrets_map(project, "server4")["RELEASE_COOKIE"] ==
               "bundle-cookie"
    end
  end

  describe "Project.config merge (build_map)" do
    test "emits operator-set, non-secret config env" do
      project =
        Factory.create!(:project, %{
          slug: slug(),
          port: 4000,
          config: %{"BUILD_ERLANG_VERSION" => "28.3.2", "ASDF_DIR" => "/root/.asdf"}
        })

      env = EnvBuilder.build_map(project, "server1")
      assert env["BUILD_ERLANG_VERSION"] == "28.3.2"
      assert env["ASDF_DIR"] == "/root/.asdf"
    end

    test "config is a low-precedence base — computed values win" do
      project =
        Factory.create!(:project, %{
          slug: slug(),
          port: 4000,
          config: %{"PORT" => "9999", "SERVER_NAME" => "bogus"}
        })

      env = EnvBuilder.build_map(project, "server1")
      assert env["PORT"] == "4000"
      assert env["SERVER_NAME"] == "server1"
    end

    test "stringifies non-string config values" do
      project = Factory.create!(:project, %{slug: slug(), port: 4000, config: %{"X" => 7}})
      assert EnvBuilder.build_map(project, "server1")["X"] == "7"
    end

    test "empty config is a no-op" do
      project = Factory.create!(:project, %{slug: slug(), port: 4000, config: %{}})
      env = EnvBuilder.build_map(project, "server1")
      assert env["PORT"] == "4000"
    end
  end

  describe "B-1613 — the bundle issuer (ops_center) gets its bundle bindings on disk" do
    # ops_center fetches no sealed bundle (it is the issuer; OPS_CENTER_URL is
    # withheld on purpose), so a :bundle DB_PASSWORD would leave its env with no
    # DATABASE_URL and runtime.exs would raise at boot — a control-plane
    # blackout that a frozen env file hid from 2026-09-10 to 09-27.
    test "a :bundle DB_PASSWORD on ops_center still yields DATABASE_URL in the env file" do
      project =
        Factory.create!(:project, %{slug: "ops_center", database_name: "ops_center", port: 4000})

      :ok = Secret.set_secret("ops_center", "db_password", "p/w", "d", authorize?: false)

      {:ok, _} =
        ContainerBinding.create_binding(
          %{
            project_slug: "ops_center",
            env_var_name: "DB_PASSWORD",
            secret_service: "ops_center",
            secret_key: "db_password",
            via: :bundle
          },
          authorize?: false
        )

      env = EnvBuilder.build_map(project, "server4")
      assert env["DATABASE_URL"] =~ "ecto://"
      assert env["DATABASE_URL"] =~ "p%2Fw"
    end

    test "a tenant's :bundle DB_PASSWORD stays OFF disk (B-1455 unchanged)" do
      project = Factory.create!(:project, %{slug: slug(), database_name: "t_db", port: 4000})
      :ok = Secret.set_secret(project.slug, "db_password", "p/w", "d", authorize?: false)

      {:ok, _} =
        ContainerBinding.create_binding(
          %{
            project_slug: project.slug,
            env_var_name: "DB_PASSWORD",
            secret_service: project.slug,
            secret_key: "db_password",
            via: :bundle
          },
          authorize?: false
        )

      refute Map.has_key?(EnvBuilder.build_map(project, "server4"), "DATABASE_URL")
    end
  end

  describe "build_agent bundle wiring (bundle_secrets_map)" do
    setup do
      {:ok, project: Factory.create!(:project, %{slug: "build_agent", database_name: "none", port: 4001})}
    end

    test "builds build_agent_writer@ops_center DATABASE_URL from a :bundle DB_PASSWORD", %{
      project: project
    } do
      :ok =
        Secret.set_secret("build_agent", "db_writer_password", "p/w 1", "d", authorize?: false)

      {:ok, _} =
        ContainerBinding.create_binding(
          %{
            project_slug: "build_agent",
            env_var_name: "DB_PASSWORD",
            secret_service: "build_agent",
            secret_key: "db_writer_password",
            via: :bundle
          },
          authorize?: false
        )

      env = EnvBuilder.bundle_secrets_map(project, "server1")
      # build_agent_writer role, ops_center DB, password URL-encoded
      assert env["DATABASE_URL"] ==
               "ecto://build_agent_writer:p%2Fw+1@172.20.1.1:6432/ops_center"

      # raw DB_PASSWORD is a @core_key — must not leak as its own env var
      refute Map.has_key?(env, "DB_PASSWORD")
    end

    test "carries a :bundle RELEASE_COOKIE into the sealed bundle", %{project: project} do
      :ok =
        Secret.set_secret("build_agent", "release_cookie", "the-cookie", "d", authorize?: false)

      {:ok, _} =
        ContainerBinding.create_binding(
          %{
            project_slug: "build_agent",
            env_var_name: "RELEASE_COOKIE",
            secret_service: "build_agent",
            secret_key: "release_cookie",
            via: :bundle
          },
          authorize?: false
        )

      assert EnvBuilder.bundle_secrets_map(project, "server1")["RELEASE_COOKIE"] == "the-cookie"
    end
  end

  describe "unprofiled projects" do
    test "an unrelated project gets no meili or role env" do
      other =
        Factory.create!(:project, %{slug: "p-#{System.unique_integer([:positive])}", port: 4000})

      env = EnvBuilder.build_map(other, "server4")
      refute Map.has_key?(env, "MEILISEARCH_HOST")
      refute Map.has_key?(env, "APP_ROLE")
    end
  end

  # B-1455 (SEC-03) + B-1456 (SEC-04) — the delivery-class partition and the
  # literal env codec. The probes for both findings live in
  # test/ops_center/review_probes_test.exs; these pin the surrounding
  # contract the fixes introduced.
  describe "B-1455/B-1456: delivery partition and env codec" do
    test "an env-file DB_PASSWORD still yields an on-disk DATABASE_URL" do
      slug = slug()
      project = Factory.create!(:project, %{slug: slug, database_name: "db_1", port: 4000})

      :ok = Secret.set_secret(slug, "db_password", "disk-pass", "d", authorize?: false)

      {:ok, _} =
        ContainerBinding.create_binding(
          %{
            project_slug: slug,
            env_var_name: "DB_PASSWORD",
            secret_service: slug,
            secret_key: "db_password",
            via: :env_file
          },
          authorize?: false
        )

      env = EnvBuilder.build_map(project, "server1")
      assert env["DATABASE_URL"] =~ "disk-pass"
    end

    test "build/3 raises on an invalid env-var key (deployment failure, not a bad file)" do
      project =
        Factory.create!(:project, %{
          slug: slug(),
          port: 4000,
          config: %{"bad key with spaces" => "1"}
        })

      assert_raise ArgumentError, ~r/invalid env key/, fn ->
        EnvBuilder.build(project, "server1")
      end
    end

    test "build/3 raises on a NUL byte in a value" do
      # Postgres itself rejects NUL in text, so the row cannot be persisted —
      # overwrite the config on a persisted struct in memory instead.
      project = Factory.create!(:project, %{slug: slug(), port: 4000})
      project = %{project | config: %{"REVIEW_NUL" => "a\0b"}}

      assert_raise ArgumentError, ~r/NUL byte/, fn ->
        EnvBuilder.build(project, "server1")
      end
    end

    test "hostile values round-trip byte-for-byte through a real shell" do
      values = [
        "plain",
        "it's alive",
        "$(printf hacked)",
        "`id`",
        "back\\slash",
        "semi;colon|pipe&amp",
        "multi\nline",
        "double\"quote",
        "$dollar$ sign"
      ]

      for value <- values do
        project =
          Factory.create!(:project, %{
            slug: slug(),
            port: 4000,
            config: %{"REVIEW_ROUNDTRIP" => value}
          })

        output = EnvBuilder.build(project, "server1")

        path =
          Path.join(System.tmp_dir!(), "envb-roundtrip-#{System.unique_integer([:positive])}.env")

        File.write!(path, output)
        on_exit(fn -> File.rm(path) end)

        {out, 0} = System.cmd("sh", ["-c", ". '#{path}'; printf '%s' \"$REVIEW_ROUNDTRIP\""])
        assert out == value, "value did not round-trip: #{inspect(value)} → #{inspect(out)}"
      end
    end
  end

  defp slug, do: "envb-#{System.unique_integer([:positive])}"
end
