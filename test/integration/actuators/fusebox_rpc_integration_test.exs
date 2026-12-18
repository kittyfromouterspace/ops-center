defmodule OpsCenter.Integration.Actuators.FuseboxRpcIntegrationTest do
  @moduledoc """
  End-to-end coverage for the only untested wire on the critical path:
  the Erlang RPC between
  `OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox` (caller, in
  ops_center) and `Fusebox.ControlPlane.apply_version/4` /
  `apply_config/3` (receiver, in fusebox).

  We start a real peer Erlang node with `:peer.start_link/1`, push a
  stub `Fusebox.ControlPlane` module onto it, and have the actuator
  RPC into it. No mocking of distribution.

  See the unit test (`fusebox_test.exs`) for pre-flight + node-mapping
  coverage.
  """

  # async: false because this test mutates process-global app config
  # (the FirecrackerManager :fusebox_mgmt_ips map) and starts a peer
  # Erlang node. Peer nodes are heavyweight; serial execution is fine.
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox, as: FuseboxActuator
  alias OpsCenter.ControlPlane.Reconciler.Decision
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Test.FuseboxStub.Peer, as: StubPeer

  @moduletag :capture_log
  @moduletag :integration

  setup do
    # The recorder process is the *test process itself*. The stub on
    # the peer forwards each call as a message; the test pattern-matches
    # the message, decides what to return, and ships the reply back.
    recorder = self()

    {:ok, node, peer_pid} = StubPeer.start(recorder)

    # The actuator builds the target node atom via
    # FirecrackerManager.fusebox_node/1, which constructs
    # `:"<prefix>@<mgmt_ip>"`. Configure both halves so the resulting
    # atom matches the peer node we just got back.
    [peer_name, peer_host] = String.split(Atom.to_string(node), "@", parts: 2)

    prev = Application.get_env(:ops_center, FirecrackerManager, [])

    Application.put_env(
      :ops_center,
      FirecrackerManager,
      prev
      |> Keyword.put(:fusebox_mgmt_ips, %{
        "server1" => peer_host,
        "server2" => "unreachable.invalid"
      })
      |> Keyword.put(:fusebox_node_prefix, peer_name)
      |> Keyword.put(:fusebox_cookie, :fusebox_stub_cookie)
    )

    on_exit(fn ->
      StubPeer.stop(peer_pid)
      Application.put_env(:ops_center, FirecrackerManager, prev)
    end)

    %{peer_node: node, peer_pid: peer_pid}
  end

  describe "apply_version/1 over real Erlang RPC" do
    test "happy path: call lands on the stub with expected args and result propagates", %{
      peer_node: node
    } do
      project = Factory.create!(:project, %{slug: "rpc-happy-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      ctx =
        build_ctx(project, server,
          desired_version: "v-#{int()}",
          desired_config_hash: "cfg-#{int()}",
          source_ref: "abc1234",
          replica_servers: ["server1", "server2"]
        )

      # Run the RPC in a task so we can simultaneously pattern-match
      # the forwarded stub call and reply to it.
      task = Task.async(fn -> FuseboxActuator.apply_version(ctx) end)

      ref = expect_call!(:apply_version, project.slug, ctx, node)
      reply!(ref, :ok)

      assert :ok = Task.await(task, 5_000)
    end

    test "error propagation: stub returns {:error, :something_specific}, actuator passes it through",
         %{peer_node: node} do
      project = Factory.create!(:project, %{slug: "rpc-err-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      ctx = build_ctx(project, server, desired_version: "v-#{int()}")

      task = Task.async(fn -> FuseboxActuator.apply_version(ctx) end)

      ref = expect_call!(:apply_version, project.slug, ctx, node)
      reply!(ref, {:error, :something_specific})

      assert {:error, :something_specific} = Task.await(task, 5_000)
    end

    @tag timeout: 10_000
    test "timeout mapping: a slow stub plus tight RPC budget yields {:error, :timeout}", %{
      peer_node: node
    } do
      # Note: the production actuator hardcodes a 5-minute RPC budget
      # (`@timeout_apply_version 300_000`). Driving an end-to-end
      # actuator timeout in a test would either require a 5-minute
      # wall-clock wait or a code change to expose the timeout. The
      # task constraints forbid the code change, and a 5-minute test
      # is unacceptable. Instead, this test verifies the same wire +
      # the same translation table directly: it issues `:rpc.call/5`
      # with a tight budget against the real peer running the real
      # stub, then maps the result through the same shape the actuator
      # uses (`rpc_call/5` in fusebox.ex). If the peer + stub + cookie
      # + module-load + distribution work end-to-end, this test goes
      # green; if any of those break, this test catches it before the
      # actuator ever sees a slow Fusebox.
      project = Factory.create!(:project, %{slug: "rpc-timeout-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      ctx = build_ctx(project, server, desired_version: "v-#{int()}")
      slug = ctx.project.slug

      args = [
        slug,
        ctx.decision.desired_version,
        ctx.decision.desired_config_hash,
        [replica_servers: ctx.intent.replica_servers, source_ref: ctx.intent.source_ref]
      ]

      task =
        Task.async(fn ->
          # 200ms RPC budget — the stub is told to sleep 2s.
          case :rpc.call(node, Fusebox.ControlPlane, :apply_version, args, 200) do
            :ok -> :ok
            {:error, reason} -> {:error, reason}
            {:badrpc, :timeout} -> {:error, :timeout}
            {:badrpc, reason} -> {:error, {:rpc, reason}}
            other -> {:error, {:unexpected, other}}
          end
        end)

      ref = expect_call!(:apply_version, slug, ctx, node)
      reply!(ref, {:sleep, 2_000, :ok})

      assert {:error, :timeout} = Task.await(task, 5_000)
    end

    test "args integrity: replica_servers and source_ref from intent reach the stub", %{
      peer_node: node
    } do
      project = Factory.create!(:project, %{slug: "rpc-args-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      replica_servers = ["server1", "server2"]
      source_ref = "deadbeef-#{int()}"
      desired_version = "v-#{int()}"
      desired_config_hash = "cfg-#{int()}"

      ctx =
        build_ctx(project, server,
          desired_version: desired_version,
          desired_config_hash: desired_config_hash,
          source_ref: source_ref,
          replica_servers: replica_servers
        )

      task = Task.async(fn -> FuseboxActuator.apply_version(ctx) end)

      assert_receive {:fusebox_stub_call, from, ref,
                      {:apply_version, slug, ^desired_version, ^desired_config_hash, opts}},
                     5_000

      # Caller node is the test BEAM (must be distributed by now).
      assert node(from) == node
      assert slug == project.slug

      # opts came across as a keyword list with exactly the documented
      # keys. The actuator builds these from intent fields; this is the
      # contract Fusebox is going to consume.
      assert Keyword.fetch!(opts, :replica_servers) == replica_servers
      assert Keyword.fetch!(opts, :source_ref) == source_ref

      send(from, {:fusebox_stub_reply, ref, :ok})

      assert :ok = Task.await(task, 5_000)
    end
  end

  describe "apply_config/1 over real Erlang RPC" do
    test "happy path: stub receives (slug, config_hash, opts) and result returns", %{
      peer_node: node
    } do
      project = Factory.create!(:project, %{slug: "rpc-cfg-#{int()}"})
      server = Factory.create!(:server, %{name: "server1"})

      desired_config_hash = "cfg-#{int()}"
      replica_servers = ["server1", "server2"]
      source_ref = "ref-#{int()}"

      ctx =
        build_ctx(project, server,
          desired_version: "v-#{int()}",
          desired_config_hash: desired_config_hash,
          source_ref: source_ref,
          replica_servers: replica_servers
        )

      task = Task.async(fn -> FuseboxActuator.apply_config(ctx) end)

      assert_receive {:fusebox_stub_call, from, ref, {:apply_config, slug, ^desired_config_hash, opts}},
                     5_000

      assert node(from) == node
      assert slug == project.slug
      assert Keyword.fetch!(opts, :replica_servers) == replica_servers
      assert Keyword.fetch!(opts, :source_ref) == source_ref

      send(from, {:fusebox_stub_reply, ref, :ok})

      assert :ok = Task.await(task, 5_000)
    end
  end

  ## Helpers

  defp expect_call!(expected_action, expected_slug, ctx, expected_node) do
    desired_version = ctx.decision.desired_version
    desired_config_hash = ctx.decision.desired_config_hash

    case expected_action do
      :apply_version ->
        assert_receive {:fusebox_stub_call, from, ref,
                        {:apply_version, ^expected_slug, ^desired_version, ^desired_config_hash, _opts}},
                       5_000

        assert node(from) == expected_node
        {from, ref}

      :apply_config ->
        assert_receive {:fusebox_stub_call, from, ref, {:apply_config, ^expected_slug, ^desired_config_hash, _opts}},
                       5_000

        assert node(from) == expected_node
        {from, ref}
    end
  end

  defp reply!({pid, ref}, payload) do
    send(pid, {:fusebox_stub_reply, ref, payload})
  end

  defp build_ctx(project, server, opts) do
    desired_version = Keyword.get(opts, :desired_version, "v-#{int()}")
    desired_config_hash = Keyword.get(opts, :desired_config_hash, "cfg-#{int()}")
    source_ref = Keyword.get(opts, :source_ref, "ref-#{int()}")
    replica_servers = Keyword.get(opts, :replica_servers, [server.name])

    intent =
      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_version: desired_version,
          replica_servers: replica_servers,
          source_ref: source_ref
        },
        authorize?: false
      )
      |> Ash.create!()

    decision = %Decision{
      decision: :apply_version,
      reason: "integration-test",
      desired_version: desired_version,
      desired_config_hash: desired_config_hash
    }

    artifact = %{status: :ready, present_on_servers: [server.name]}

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
end
