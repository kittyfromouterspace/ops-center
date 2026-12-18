defmodule OpsCenter.ControlPlane.ConfigHashTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.ControlPlane.ConfigHash
  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory

  describe "hash_canonical/1" do
    test "is deterministic across processes" do
      input = %{"a" => 1, "b" => [3, 2, 1], "c" => %{"x" => "y"}}
      assert ConfigHash.hash_canonical(input) == ConfigHash.hash_canonical(input)
    end

    test "ignores top-level key insertion order" do
      a = ConfigHash.hash_canonical(%{"a" => 1, "b" => 2})
      b = ConfigHash.hash_canonical(%{"b" => 2, "a" => 1})
      assert a == b
    end

    test "ignores nested key insertion order" do
      a = ConfigHash.hash_canonical(%{"outer" => %{"a" => 1, "b" => 2}})
      b = ConfigHash.hash_canonical(%{"outer" => %{"b" => 2, "a" => 1}})
      assert a == b
    end

    test "respects list order (lists are not sets)" do
      a = ConfigHash.hash_canonical(%{"k" => [1, 2, 3]})
      b = ConfigHash.hash_canonical(%{"k" => [3, 2, 1]})
      refute a == b
    end

    test "outputs lowercase 64-char hex" do
      hash = ConfigHash.hash_canonical(%{"k" => "v"})
      assert String.length(hash) == 64
      assert hash == String.downcase(hash)
      assert Regex.match?(~r/^[0-9a-f]{64}$/, hash)
    end
  end

  describe "compute/1" do
    test "produces a hash for a project with no bindings" do
      project = Factory.create!(:project, %{slug: slug(), port: 4000})
      {:ok, hash} = ConfigHash.compute(project)
      assert String.length(hash) == 64
    end

    test "is stable for the same project on repeated calls" do
      project = Factory.create!(:project, %{slug: slug()})
      {:ok, h1} = ConfigHash.compute(project)
      {:ok, h2} = ConfigHash.compute(project)
      assert h1 == h2
    end

    test "the runtime opt-in value participates in the hash (B-4731)" do
      project =
        Factory.create!(:project, %{
          slug: slug(),
          config: %{"OPS_CENTER_RUNTIME" => "enabled"}
        })

      {:ok, enabled_hash} = ConfigHash.compute(project)

      {:ok, disabled_hash} =
        ConfigHash.compute(%{project | config: %{"OPS_CENTER_RUNTIME" => "disabled"}})

      assert disabled_hash != enabled_hash
    end

    test "changes when a project attribute that affects env changes" do
      project = Factory.create!(:project, %{slug: slug(), port: 4000})
      {:ok, h1} = ConfigHash.compute(project)

      {:ok, project} =
        project
        |> Ash.Changeset.for_update(:update, %{port: 4001}, authorize?: false)
        |> Ash.update()

      {:ok, h2} = ConfigHash.compute(project)
      refute h1 == h2
    end

    test "compute/1 sorts target_servers and domains so order does not matter" do
      shared = %{
        port: 4000,
        domain: "x.test.com",
        database_name: "x_db",
        release_name: "x",
        release_cookie: "cookie",
        network_id: nil,
        domains: ["b.test.com", "a.test.com"]
      }

      a =
        Factory.create!(
          :project,
          Map.merge(shared, %{slug: "shared-slug", target_servers: ["server1", "server2"]})
        )

      # Update the same project's target_servers to a different order; the
      # hash should not change because compute/1 sorts the array before
      # hashing.
      {:ok, h_before} = ConfigHash.compute(a)

      {:ok, a2} =
        a
        |> Ash.Changeset.for_update(:update, %{target_servers: ["server2", "server1"]}, authorize?: false)
        |> Ash.update()

      {:ok, h_after} = ConfigHash.compute(a2)
      assert h_before == h_after
    end

    test "binding addition changes the hash" do
      project = Factory.create!(:project, %{slug: slug()})
      {:ok, h1} = ConfigHash.compute(project)

      :ok =
        Secret.set_secret(
          "test_service",
          "API_KEY",
          "v1",
          "test secret",
          authorize?: false
        )

      ContainerBinding
      |> Ash.Changeset.for_create(
        :create,
        %{
          project_id: project.id,
          project_slug: project.slug,
          env_var_name: "API_KEY",
          secret_service: "test_service",
          secret_key: "API_KEY",
          is_active: true
        },
        authorize?: false
      )
      |> Ash.create!()

      {:ok, h2} = ConfigHash.compute(project)
      refute h1 == h2
    end

    test "secret rotation changes the hash even though plaintext is not touched" do
      project = Factory.create!(:project, %{slug: slug()})

      :ok =
        Secret.set_secret(
          "rot_service",
          "ROT",
          "value-1",
          "initial",
          authorize?: false
        )

      ContainerBinding
      |> Ash.Changeset.for_create(
        :create,
        %{
          project_id: project.id,
          project_slug: project.slug,
          env_var_name: "ROT",
          secret_service: "rot_service",
          secret_key: "ROT",
          is_active: true
        },
        authorize?: false
      )
      |> Ash.create!()

      {:ok, before} = ConfigHash.compute(project)

      # Guarantee the rotation lands at a strictly later updated_at —
      # microsecond precision means same-tick writes can collide.
      Process.sleep(2)

      :ok =
        Secret.set_secret(
          "rot_service",
          "ROT",
          "value-2",
          "rotated",
          authorize?: false
        )

      {:ok, after_rot} = ConfigHash.compute(project)
      refute before == after_rot
    end

    test "inactive binding is excluded from the hash" do
      project = Factory.create!(:project, %{slug: slug()})

      :ok =
        Secret.set_secret(
          "skip_service",
          "SKIP_KEY",
          "v",
          "for skip test",
          authorize?: false
        )

      binding =
        ContainerBinding
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            project_slug: project.slug,
            env_var_name: "SKIP_KEY",
            secret_service: "skip_service",
            secret_key: "SKIP_KEY",
            is_active: true
          },
          authorize?: false
        )
        |> Ash.create!()

      {:ok, with_active} = ConfigHash.compute(project)

      binding
      |> Ash.Changeset.for_update(:update, %{is_active: false}, authorize?: false)
      |> Ash.update!()

      {:ok, without} = ConfigHash.compute(project)
      refute with_active == without
    end
  end

  describe "B-815 — self-naming keys are emitted but never hashed" do
    setup do
      project =
        Factory.create!(:project, %{
          slug: slug(),
          port: 4000,
          network_id: 1,
          target_servers: ["server4"]
        })

      %{project: project}
    end

    test "the keys really are in the env output", %{project: project} do
      # Guards the test below from passing vacuously: if the feature stopped
      # emitting them, "absent from the hash" would be true for the wrong reason.
      env = EnvBuilder.platform_env_map(project, "server4")

      for key <- EnvBuilder.self_naming_keys() do
        assert Map.has_key?(env, key), "expected #{key} in platform env"
      end
    end

    test "and none of them reach the hashed canonical", %{project: project} do
      {:ok, canonical} = ConfigHash.canonical(project)
      encoded = Jason.encode!(canonical)

      for key <- EnvBuilder.self_naming_keys() do
        refute encoded =~ key,
               """
               #{key} reached desired_config_hash.

               Its only consumer is the FUSEBOX_SELF_NAME snippet injected at
               image assembly, so hashing it restarts every replica in the fleet
               to deliver a variable nothing reads yet — and the rolling gate
               will not serialize that wave, because peer_not_ready? judges a
               peer on version drift, open swaps and health, none of which move
               in a config-only wave. Both replicas restart inside the same 60s
               heartbeat window and empty the backend on both HAProxy edges.

               See EnvBuilder.self_naming_keys/0.
               """
      end
    end

    test "so adding them does not move the hash off its pre-B-815 value", %{project: project} do
      {:ok, canonical} = ConfigHash.canonical(project)

      platform_env = canonical["platform_env"]["server4"]

      assert ConfigHash.hash_canonical(canonical) ==
               canonical
               |> put_in(
                 ["platform_env", "server4"],
                 Map.drop(platform_env, EnvBuilder.self_naming_keys())
               )
               |> ConfigHash.hash_canonical()
    end
  end

  defp slug, do: "cfg-#{System.unique_integer([:positive])}"

  describe "B-2478 — the hash does not read live replica state through cluster addresses" do
    # The shape that broke: a placement-materialized project (example_app) whose
    # cluster addresses come from NetworkPool.resolve_ip/4, which reads
    # ReplicaState. Two placements co-located on server4, like web + ingest.
    @version String.duplicate("b", 64)

    setup do
      server = Factory.create!(:server, %{name: "server4"})

      project =
        Factory.create!(:project, %{
          slug: slug(),
          port: 4000,
          network_id: nil,
          vm_ip: nil,
          target_servers: ["server4"],
          config: %{"placement_materialization" => "on"},
          composition: [
            %{"name" => "default", "role" => "web", "servers" => ["server4"]},
            %{"name" => "ingest", "role" => "ingest", "servers" => ["server4"]}
          ]
        })

      Factory.create!(:server_network_pool, %{project_id: project.id, server_id: server.id})

      ProjectIntent.upsert_for_project!(
        %{project_id: project.id, desired_version: @version},
        authorize?: false
      )

      %{project: project, server: server}
    end

    defp outgoing_replica!(project, ip) do
      {:ok, server} = OpsCenter.Domain.Server.by_name("server4", authorize?: false)

      OpsCenter.Domain.ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: server.id,
          placement_name: "default",
          observed_version: String.duplicate("0", 64),
          observed_ip: ip,
          health: :ok,
          vm_name: "outgoing"
        },
        authorize?: false
      )
      |> Ash.create!()
    end

    test "an outgoing sibling holding the derived address moves the env, not the hash", %{
      project: project
    } do
      env_before = EnvBuilder.platform_env_map(project, "server4")
      ip = env_before["CLUSTER_IP"]
      assert is_binary(ip), "precondition: the project must render cluster keys"
      {:ok, before} = ConfigHash.compute(project)

      # Mid-deploy: the previous version's VM still holds the address, so the
      # pool re-derives a different one for the current version.
      outgoing_replica!(project, ip)

      assert EnvBuilder.platform_env_map(project, "server4")["CLUSTER_IP"] != ip,
             "precondition: the derivation really does move with replica state"

      assert {:ok, ^before} = ConfigHash.compute(project)
    end

    test "the hashed canonical carries the cluster shape without addresses", %{project: project} do
      {:ok, canonical} = ConfigHash.canonical(project)
      env = canonical["platform_env"]["server4"]

      refute Map.has_key?(env, "CLUSTER_NODES")
      refute Map.has_key?(env, "CLUSTER_IP")
      refute Map.has_key?(env, "RELEASE_NODE")
      refute env["CLUSTER_TOPOLOGY"] =~ "@"
      refute env["RELEASE_NODE_NAME"] =~ "@"
      assert env["CLUSTER_TOPOLOGY"] != ""
    end

    test "cluster_identity/2: a placement added moves the identity; an address or a version does not" do
      v1 = "app_aaaaaaaaaaaa"
      v2 = "app_bbbbbbbbbbbb"

      base = %{
        "CLUSTER_NODES" => "#{v1}@10.0.0.1,#{v1}@10.0.0.2",
        "RELEASE_NODE" => "#{v1}@10.0.0.1",
        "CLUSTER_IP" => "10.0.0.1"
      }

      moved = %{
        base
        | "CLUSTER_NODES" => "#{v1}@10.0.0.9,#{v1}@10.0.0.2",
          "CLUSTER_IP" => "10.0.0.9",
          "RELEASE_NODE" => "#{v1}@10.0.0.9"
      }

      added = %{base | "CLUSTER_NODES" => base["CLUSTER_NODES"] <> ",#{v1}@10.0.0.3"}
      # A version bump is delivered by apply_version (fresh env); the config hash
      # must not carry it, or the post-promotion boot sweep restarts everything.
      bumped = %{
        base
        | "CLUSTER_NODES" => "#{v2}@10.0.0.1,#{v2}@10.0.0.2",
          "RELEASE_NODE" => "#{v2}@10.0.0.1"
      }

      id = &ConfigHash.cluster_identity(&1, %{slug: "example_app"})

      assert id.(moved) == id.(base)
      refute id.(added) == id.(base)
      assert id.(bumped) == id.(base)
      assert id.(base)["CLUSTER_TOPOLOGY"] == "app,app"
    end

    test "promoting a new version does not move the hash (the 2026-11-04 window)", %{
      project: project
    } do
      {:ok, before} = ConfigHash.compute(project)

      ProjectIntent.upsert_for_project!(
        %{project_id: project.id, desired_version: String.duplicate("c", 64)},
        authorize?: false
      )

      assert {:ok, ^before} = ConfigHash.compute(project)
    end

    test "ops_center keeps its static cluster addresses in the hash (no self-restart)" do
      env = %{"CLUSTER_NODES" => "ops_center_x@172.20.4.12", "CLUSTER_IP" => "172.20.4.12"}
      assert ConfigHash.cluster_identity(env, %{slug: "ops_center"}) == env
    end
  end
end
