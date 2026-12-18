defmodule OpsCenter.ControlPlane.MeiliReplicationInheritedTasksTest do
  @moduledoc """
  B-3420. A forced ship carries the builder's in-flight task queue inside the
  ZFS snapshot; a freshly activated serving node must cancel those inherited
  tasks instead of re-indexing the builder's batch itself.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.ControlPlane.MeiliReplication

  @target %{server: "server4", base_dataset: "rpool/meili_recvbase"}
  # The sequencer never takes a host out unless a peer keeps serving.
  @peer %{server: "server5", base_dataset: "hot/meili_recvbase"}

  setup do
    prev = Application.get_env(:ops_center, :meili_replication)

    Application.put_env(:ops_center, :meili_replication,
      activation_enabled: true,
      serving_targets: [@target, @peer]
    )

    on_exit(fn -> Application.put_env(:ops_center, :meili_replication, prev || []) end)

    {:ok, world} = Agent.start_link(fn -> %{pool: :up, activations: 0} end)
    {:ok, world: world}
  end

  defp fake_rpc(world, activate_result) do
    fn
      "server5", :meili_replica_state, _args, _timeout ->
        %{received_hwm: "h2", adopted_hwm: "h2"}

      "server5", :meili_pool_state, _args, _timeout ->
        :up

      "server5", :meili_pool_out, _args, _timeout ->
        :ok

      "server5", :meili_pool_in, _args, _timeout ->
        :ok

      "server4", :meili_replica_state, _args, _timeout ->
        %{received_hwm: "h2", adopted_hwm: "h1"}

      "server4", :meili_pool_state, _args, _timeout ->
        Agent.get(world, & &1.pool)

      "server4", :meili_pool_out, _args, _timeout ->
        Agent.update(world, &put_in(&1.pool, :maint))
        :ok

      "server4", :meili_activate, _args, _timeout ->
        Agent.update(world, fn st -> %{st | activations: st.activations + 1} end)
        activate_result

      "server4", :meili_warm_status, _args, _timeout ->
        %{state: :absent, status: %{}}

      other, fun, args, timeout ->
        flunk("unexpected RPC #{inspect({other, fun, args, timeout})}")
    end
  end

  # Drive the roll to the disruptive step: tick 1 gates the host out, tick 2
  # activates it. The cancel function is injected, so no real HTTP is issued.
  defp roll_to_activate(world, cancel_fun, activate_result \\ {:ok, "h2"}) do
    rpc = fake_rpc(world, activate_result)
    ready = fn _ -> true end

    {:ok, %{action: {:gated_out, "server4"}}} =
      MeiliReplication.activate_once(rpc, ready, cancel_fun)

    MeiliReplication.activate_once(rpc, ready, cancel_fun)
  end

  describe "cancel_inherited_tasks/2" do
    test "posts to the serving host's cancel endpoint with the master key" do
      parent = self()

      result =
        MeiliReplication.cancel_inherited_tasks("server4", fn url, headers ->
          send(parent, {:post, url, headers})
          {:ok, %{status: 200, body: %{"taskUid" => 700_400}}}
        end)

      assert result == :ok
      assert_receive {:post, url, headers}
      assert url =~ "/tasks/cancel?statuses=enqueued,processing"
      assert url =~ ":7701"
      assert headers == []
    end

    test "a non-2xx response, a transport error and a raise are errors, never a crash" do
      assert {:error, {:http, 503, "down"}} =
               MeiliReplication.cancel_inherited_tasks("server4", fn _, _ ->
                 {:ok, %{status: 503, body: "down"}}
               end)

      assert {:error, :timeout} =
               MeiliReplication.cancel_inherited_tasks("server4", fn _, _ ->
                 {:error, :timeout}
               end)

      assert {:error, {:exception, _}} =
               MeiliReplication.cancel_inherited_tasks("server4", fn _, _ -> raise "boom" end)
    end
  end

  describe "wired into activation" do
    test "a successful activate cancels the inherited queue exactly once", %{world: world} do
      parent = self()

      cancel = fn server ->
        send(parent, {:cancel, server})
        :ok
      end

      assert {:ok, %{action: {:activated, "server4", {:ok, "h2"}}}} =
               roll_to_activate(world, cancel)

      assert_receive {:cancel, "server4"}
      refute_receive {:cancel, _}
      assert Agent.get(world, & &1.activations) == 1
    end

    test "a failed activate does not cancel anything", %{world: world} do
      parent = self()

      cancel = fn _ ->
        send(parent, :cancel)
        :ok
      end

      assert {:ok, %{action: {:activated, "server4", {:error, :boom}}}} =
               roll_to_activate(world, cancel, {:error, :boom})

      refute_receive :cancel
      assert Agent.get(world, & &1.activations) == 1
    end

    test "a cancel failure never blocks the roll", %{world: world} do
      assert {:ok, %{action: {:activated, "server4", {:ok, "h2"}}}} =
               roll_to_activate(world, fn _ -> {:error, :connection_refused} end)
    end
  end
end
