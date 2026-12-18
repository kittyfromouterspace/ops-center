defmodule OpsCenter.ControlPlane.MeiliReplicationActivationTest do
  # async: false — toggles the :meili_replication application env.
  use ExUnit.Case, async: false

  alias OpsCenter.ControlPlane.MeiliReplication

  @t4 %{server: "server4", base_dataset: "hot/meili-base-s4"}
  @t5 %{server: "server5", base_dataset: "hot/meili-base-s5"}

  setup do
    prev = Application.get_env(:ops_center, :meili_replication)
    on_exit(fn -> Application.put_env(:ops_center, :meili_replication, prev || []) end)
    :ok
  end

  defp configure(opts) do
    Application.put_env(
      :ops_center,
      :meili_replication,
      Keyword.merge(
        [activation_enabled: true, serving_targets: [@t4, @t5]],
        opts
      )
    )
  end

  # Stateful fake of the fusebox activation surface + a modelled HAProxy pool.
  #   hosts: per-server %{received, adopted}
  #   pool:  per TARGET server (:up | :maint). B-303: HAProxy labels are relative
  #          per host (meili-local = the host's own, meili-peer = the other), so a
  #          pool op on (host, label) resolves to a target server; a host is "out"
  #          when its own meili (meili-local in its OWN HAProxy) is maint.
  defp fake_world(hosts) do
    {:ok, pid} =
      Agent.start_link(fn -> %{hosts: hosts, pool: %{"server4" => :up, "server5" => :up}} end)

    pid
  end

  # (host, label) → the target server the label refers to on that host.
  defp label_target(host, "meili-local"), do: host
  defp label_target(host, "meili-peer"), do: Enum.find(["server4", "server5"], &(&1 != host))

  defp target(st),
    do: st.hosts |> Map.values() |> Enum.map(& &1.received) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)

  defp fake_rpc(pid) do
    fn server, fun, args, _timeout ->
      Agent.get_and_update(pid, fn st -> handle(server, fun, args, st) end)
    end
  end

  defp handle(server, :meili_replica_state, _args, st) do
    h = st.hosts[server] || %{received: nil, adopted: nil}
    {%{received_hwm: h.received, adopted_hwm: h.adopted}, st}
  end

  defp handle(host, :meili_pool_state, [label, _], st), do: {st.pool[label_target(host, label)], st}

  # Like fusebox: a host can only clone an hwm it has received.
  defp handle(server, :meili_activate, [hwm, _opts], st) do
    st = Map.update(st, :activations, [{server, hwm}], &[{server, hwm} | &1])

    if st.hosts[server].received == hwm do
      {{:ok, hwm}, put_in(st.hosts[server].adopted, hwm)}
    else
      {{:error, {:missing_snapshot, "rpool/meili_recvbase@meili-#{hwm}"}}, st}
    end
  end

  defp handle(host, :meili_pool_out, [label, _], st), do: {:ok, put_in(st.pool[label_target(host, label)], :maint)}

  defp handle(host, :meili_pool_in, [label, _], st), do: {:ok, put_in(st.pool[label_target(host, label)], :up)}

  # B-1958: per-server prewarm status; never warmed unless a test sets one.
  defp handle(server, :meili_warm_status, [], st),
    do: {get_in(st, [Access.key(:warm, %{}), server]) || %{state: :absent, status: %{}}, st}

  defp put_warm(pid, server, warm),
    do: Agent.update(pid, &Map.update(&1, :warm, %{server => warm}, fn w -> Map.put(w, server, warm) end))

  # readiness: a host is ready once its live meili serves the target set.
  defp fake_ready(pid) do
    fn server ->
      st = Agent.get(pid, & &1)
      st.hosts[server].adopted == target(st)
    end
  end

  describe "ships-dark gate" do
    test "activation disabled → no-op, no RPCs" do
      configure(activation_enabled: false)

      assert MeiliReplication.activate_once(fn _, _, _, _ -> flunk("must not RPC") end, fn _ ->
               flunk("no ready")
             end) ==
               {:ok, :disabled}
    end

    test "no serving targets → no-op" do
      configure(serving_targets: [])

      assert MeiliReplication.activate_once(fn _, _, _, _ -> flunk("must not RPC") end, fn _ ->
               false
             end) ==
               {:ok, :no_targets}
    end
  end

  describe "full rolling activation (zero search downtime)" do
    test "both hosts activate h1→h2 one at a time; never both out of the pool" do
      configure([])

      pid =
        fake_world(%{
          "server4" => %{received: "h2", adopted: "h1"},
          "server5" => %{received: "h2", adopted: "h1"}
        })

      rpc = fake_rpc(pid)
      ready = fake_ready(pid)

      Enum.reduce_while(1..30, nil, fn _, _ ->
        # invariant BEFORE each step: at most one server held out, at least one serving
        pool = Agent.get(pid, & &1.pool)
        out = Enum.count(pool, fn {_, s} -> s == :maint end)
        assert out <= 1, "two meili servers held out at once: #{inspect(pool)}"

        assert Enum.any?(pool, fn {_, s} -> s == :up end),
               "no meili server serving: #{inspect(pool)}"

        {:ok, %{action: action}} = MeiliReplication.activate_once(rpc, ready, fn _ -> :ok end)
        if action == :converged, do: {:halt, :ok}, else: {:cont, nil}
      end)

      st = Agent.get(pid, & &1)
      assert st.hosts["server4"].adopted == "h2"
      assert st.hosts["server5"].adopted == "h2"
      assert st.pool == %{"server4" => :up, "server5" => :up}
    end

    test "converged when both hosts already serve the target" do
      configure([])

      pid =
        fake_world(%{
          "server4" => %{received: "h2", adopted: "h2"},
          "server5" => %{received: "h2", adopted: "h2"}
        })

      assert {:ok, %{action: :converged, target: "h2"}} =
               MeiliReplication.activate_once(fake_rpc(pid), fake_ready(pid), fn _ -> :ok end)
    end

    test "a host that hasn't received the new set is left serving the old one (no wait stall)" do
      configure([])

      pid =
        fake_world(%{
          "server4" => %{received: "h2", adopted: "h1"},
          "server5" => %{received: "h1", adopted: "h1"}
        })

      rpc = fake_rpc(pid)
      ready = fake_ready(pid)

      Enum.reduce_while(1..30, nil, fn _, _ ->
        pool = Agent.get(pid, & &1.pool)
        assert Enum.count(pool, fn {_, s} -> s == :maint end) <= 1
        {:ok, %{action: action}} = MeiliReplication.activate_once(rpc, ready, fn _ -> :ok end)
        if action == :converged, do: {:halt, :ok}, else: {:cont, nil}
      end)

      st = Agent.get(pid, & &1)
      assert st.hosts["server4"].adopted == "h2"
      assert st.hosts["server5"].adopted == "h1"
      assert st.pool == %{"server4" => :up, "server5" => :up}
    end
  end

  describe "a held-out host activates what it has received" do
    # 2026-10-13 05:26Z: server5 was gated out to roll; a newer ship then landed on
    # server4 first, moving the fleet target past what server5 held. Activating the
    # target failed missing_snapshot every tick for 16 min with server5 out.
    test "activates its own received hwm, not a newer target only the peer holds" do
      configure([])

      pid =
        fake_world(%{
          "server4" => %{received: "h3", adopted: "h3"},
          "server5" => %{received: "h2", adopted: "h1"}
        })

      Agent.update(pid, &put_in(&1.pool["server5"], :maint))

      assert {:ok, %{target: "h3", action: {:activated, "server5", {:ok, "h2"}}}} =
               MeiliReplication.activate_once(fake_rpc(pid), fn _ -> false end, fn _ -> :ok end)

      st = Agent.get(pid, & &1)
      assert st.activations == [{"server5", "h2"}]
      assert st.hosts["server5"].adopted == "h2"
    end
  end

  describe "B-1958 warm-before-ready" do
    # server4 is out of the pool, activated onto the target, Meili healthy.
    defp warming_world do
      pid =
        fake_world(%{
          "server4" => %{received: "h2", adopted: "h2"},
          "server5" => %{received: "h2", adopted: "h2"}
        })

      Agent.update(pid, fn st -> put_in(st.pool["server4"], :maint) end)
      pid
    end

    test "a healthy host whose prewarm is running stays out of the pool" do
      configure([])
      pid = warming_world()
      now = System.os_time(:second)

      put_warm(pid, "server4", %{
        state: :running,
        status: %{"state" => "running", "started_at" => now - 30}
      })

      assert {:ok, %{action: {:verifying, "server4"}}} =
               MeiliReplication.activate_once(fake_rpc(pid), fake_ready(pid), fn _ -> :ok end)

      assert Agent.get(pid, & &1.pool["server4"]) == :maint
    end

    test "it returns once the prewarm is done" do
      configure([])
      pid = warming_world()
      put_warm(pid, "server4", %{state: :done, status: %{"state" => "done"}})

      assert {:ok, %{action: {:returned, "server4"}}} =
               MeiliReplication.activate_once(fake_rpc(pid), fake_ready(pid), fn _ -> :ok end)

      assert Agent.get(pid, & &1.pool["server4"]) == :up
    end

    test "a prewarm past warm_max_ms never strands the host" do
      configure(warm_max_ms: to_timeout(minute: 15))
      pid = warming_world()
      long_ago = System.os_time(:second) - 16 * 60

      put_warm(pid, "server4", %{
        state: :running,
        status: %{"state" => "running", "started_at" => long_ago}
      })

      assert {:ok, %{action: {:returned, "server4"}}} =
               MeiliReplication.activate_once(fake_rpc(pid), fake_ready(pid), fn _ -> :ok end)
    end

    test "a host that never warmed (no helper, older fusebox) returns as before" do
      configure([])
      pid = warming_world()

      assert {:ok, %{action: {:returned, "server4"}}} =
               MeiliReplication.activate_once(fake_rpc(pid), fake_ready(pid), fn _ -> :ok end)
    end
  end

  describe "warm_settled?/3 (B-1958 pure gate)" do
    @max 900_000

    test "only an in-flight run younger than the cap holds a host" do
      running = fn started ->
        %{state: :running, status: %{"state" => "running", "started_at" => started}}
      end

      refute MeiliReplication.warm_settled?(running.(1_000), 1_000 + 60, @max)
      assert MeiliReplication.warm_settled?(running.(1_000), 1_000 + 900, @max)
    end

    test "running with last run's status file (first instant of a run) waits a tick" do
      refute MeiliReplication.warm_settled?(
               %{state: :running, status: %{"state" => "done", "started_at" => 1}},
               999_999,
               @max
             )
    end

    test "done, failed, absent and unreadable replies are all settled (fail-open)" do
      for warm <- [
            %{state: :done},
            %{state: :failed},
            %{state: :absent},
            :error,
            {:badrpc, :undef},
            nil
          ] do
        assert MeiliReplication.warm_settled?(warm, 0, @max), inspect(warm)
      end
    end
  end

  describe "two-out deadlock recovery (B-549)" do
    test "both hosts stuck out of pool → recovers (pool-in) and converges, never errors" do
      configure([])

      pid =
        fake_world(%{
          "server4" => %{received: "h2", adopted: "h1"},
          "server5" => %{received: "h2", adopted: "h1"}
        })

      # Inject the deadlock: BOTH serving hosts held out of the pool (the prod
      # 2026-07-09 state — both `maint` ~29h). Pre-B-549 the controller returned
      # {:error, :two_hosts_out} every tick forever.
      Agent.update(pid, fn st -> %{st | pool: %{"server4" => :maint, "server5" => :maint}} end)

      rpc = fake_rpc(pid)
      ready = fake_ready(pid)

      Enum.reduce_while(1..40, nil, fn i, _ ->
        {result, _} = {MeiliReplication.activate_once(rpc, ready, fn _ -> :ok end), i}
        # never aborts — the deadlock self-heals through pool-in + the normal roll
        assert match?({:ok, _}, result), "tick #{i} did not return :ok — got #{inspect(result)}"
        {:ok, %{action: action}} = result

        # once recovery has pooled one host back in, the one-at-a-time invariant holds
        pool = Agent.get(pid, & &1.pool)

        if i > 1 do
          assert Enum.count(pool, fn {_, s} -> s == :maint end) <= 1,
                 "tick #{i}: two hosts out after recovery started: #{inspect(pool)}"
        end

        if action == :converged, do: {:halt, :ok}, else: {:cont, nil}
      end)

      st = Agent.get(pid, & &1)
      assert st.hosts["server4"].adopted == "h2"
      assert st.hosts["server5"].adopted == "h2"
      assert st.pool == %{"server4" => :up, "server5" => :up}
    end

    test "first recovery tick pools a host IN (never restarts while the peer is out)" do
      configure([])

      pid =
        fake_world(%{
          "server4" => %{received: "h2", adopted: "h1"},
          "server5" => %{received: "h2", adopted: "h1"}
        })

      Agent.update(pid, fn st -> %{st | pool: %{"server4" => :maint, "server5" => :maint}} end)

      {:ok, %{action: action}} =
        MeiliReplication.activate_once(fake_rpc(pid), fake_ready(pid), fn _ -> :ok end)

      # the recovery action must be a return (pool-in), NOT an activate (restart)
      assert match?({:returned, _}, action), "expected a pool-in, got #{inspect(action)}"
      pool = Agent.get(pid, & &1.pool)

      assert Enum.count(pool, fn {_, s} -> s == :up end) == 1,
             "recovery must serve at least one host"
    end
  end

  describe "activation_status/2 (observe-only, for /drift)" do
    test "[] hosts while dark (no serving targets)" do
      configure(serving_targets: [])

      status =
        MeiliReplication.activation_status(fn _, _, _, _ -> flunk("no RPC") end, fn _ -> false end)

      assert status.hosts == [] and status.next == :converged
    end

    test "reports target + per-host state + the next move without dispatching" do
      configure([])

      pid =
        fake_world(%{
          "server4" => %{received: "h2", adopted: "h1"},
          "server5" => %{received: "h2", adopted: "h2"}
        })

      status = MeiliReplication.activation_status(fake_rpc(pid), fake_ready(pid))
      assert status.target == "h2"
      assert status.next == {:gate_out, "server4"}
      # observe-only: nothing changed
      assert Agent.get(pid, & &1.pool) == %{"server4" => :up, "server5" => :up}
    end
  end

  describe "gated_out_hosts/1" do
    test "only hosts whose own meili-local is in maintenance; unreadable fails loud" do
      configure([])

      rpc = fn
        "server4", :meili_pool_state, ["meili-local", []], _ -> :up
        "server5", :meili_pool_state, ["meili-local", []], _ -> :maint
      end

      assert MeiliReplication.gated_out_hosts(rpc) == MapSet.new(["server5"])

      boom = fn _, _, _, _ -> exit(:timeout) end
      assert MeiliReplication.gated_out_hosts(boom) == MapSet.new()
    end
  end

  describe "warm_summary/1" do
    test "summarises the pread and the replay passes" do
      warm = %{
        state: :done,
        status: %{
          "read_bytes" => 2_645_839_872,
          "secs" => 14.8,
          "total_secs" => 95.2,
          "replay" => %{"outcome" => "settled", "passes" => [%{"p95" => 3073}, %{"p95" => 420}]}
        }
      }

      assert MeiliReplication.warm_summary(warm) ==
               "state=done read_bytes=2645839872 pread_s=14.8 replay=settled passes_p95_ms=[3073→420] total_s=95.2"
    end

    test "an older helper (no replay) or an unreadable reply still logs" do
      assert MeiliReplication.warm_summary(%{state: :done, status: %{"read_bytes" => 1}}) =~
               "replay=none passes_p95_ms=[]"

      assert MeiliReplication.warm_summary(:error) =~ "state=unknown"
    end
  end
end
