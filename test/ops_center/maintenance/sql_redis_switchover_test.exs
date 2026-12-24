defmodule OpsCenter.Maintenance.SqlRedisSwitchoverTest do
  # B-47: reboot waves move the MySQL primary and the Redis master off a host
  # first, only while the reboot leaves a majority, and wait for the members to
  # be back before the next host.
  use ExUnit.Case, async: false

  alias OpsCenter.Maintenance.SqlRedisSwitchover, as: S

  defp mysql(state, role, weight \\ 50, online \\ 3, members \\ 3),
    do: %{
      "member_state" => state,
      "member_role" => role,
      "member_weight" => weight,
      "members_online" => online,
      "members" => members
    }

  defp redis_master(replicas \\ 2),
    do: %{"role" => "master", "connected_replicas" => replicas, "good_replicas" => replicas}

  defp redis_replica(link \\ "up"), do: %{"role" => "slave", "master_link_status" => link, "connected_replicas" => 0}

  # server1 MySQL primary + Redis master; server2 secondary/replica; server3 the voter.
  defp healthy do
    %{
      "server1" => {:ok, %{"mysql" => mysql("ONLINE", "PRIMARY"), "redis" => redis_master()}},
      "server2" => {:ok, %{"mysql" => mysql("ONLINE", "SECONDARY"), "redis" => redis_replica()}},
      "server3" => {:ok, %{"mysql" => mysql("ONLINE", "SECONDARY", 0), "redis" => redis_replica()}}
    }
  end

  @quorum {:ok, %{"ckquorum_ok" => true, "master" => "10.0.0.1:6380"}}

  describe "fence_decision/4" do
    test "a healthy fleet may lose one host" do
      assert S.fence_decision(healthy(), true, @quorum, 3) == :ok
    end

    test "no group and no Sentinel anywhere: nothing to fence" do
      facts = %{"server1" => {:error, :not_running}, "server2" => {:ok, %{}}}
      assert S.fence_decision(facts, false, {:error, :no_redis}, 3) == :ok
    end

    test "a MySQL member already down: the reboot would lose the majority" do
      facts =
        healthy()
        |> Map.put(
          "server2",
          {:ok, %{"mysql" => mysql("ONLINE", "SECONDARY", 50, 2, 3), "redis" => redis_replica()}}
        )
        |> Map.put("server3", {:error, :not_running})

      assert {:refuse, "mysql_majority_at_risk", detail} =
               S.fence_decision(facts, true, @quorum, 3)

      assert detail =~ "2 of 3"
    end

    test "a member still RECOVERING counts as not ONLINE" do
      facts =
        Map.put(
          healthy(),
          "server3",
          {:ok, %{"mysql" => mysql("RECOVERING", "SECONDARY", 0, 2, 3)}}
        )

      facts =
        Map.update!(facts, "server1", fn {:ok, f} ->
          {:ok, %{f | "mysql" => mysql("ONLINE", "PRIMARY", 50, 2, 3)}}
        end)

      assert {:refuse, "mysql_majority_at_risk", _} = S.fence_decision(facts, true, @quorum, 3)
    end

    test "a known group with no readable facts is refused, not skipped" do
      facts = %{"server1" => {:error, :timeout}, "server2" => {:error, :not_running}}

      assert {:refuse, "mysql_facts_unreadable", detail} =
               S.fence_decision(facts, true, @quorum, 3)

      assert detail =~ "server1"
    end

    test "a host agent without the checker module is named" do
      facts = Map.put(healthy(), "server4", {:error, :no_agent_support})
      assert {:refuse, "host_agent_outdated", detail} = S.fence_decision(facts, true, @quorum, 3)
      assert detail =~ "server4"
    end

    test "an outdated agent is named even where no host reports MySQL or Redis (Redis-only fleets mid-upgrade)" do
      facts = %{
        "server1" => {:error, :no_agent_support},
        "server2" => {:error, :no_agent_support}
      }

      assert {:refuse, "host_agent_outdated", detail} =
               S.fence_decision(facts, false, {:error, :no_redis}, 0)

      assert detail =~ "server1, server2"

      assert {:refuse, "host_agent_outdated", _} =
               S.fence_decision(facts, true, {:error, :no_redis}, 0)
    end

    test "a Redis replica with its link down" do
      facts =
        Map.put(
          healthy(),
          "server2",
          {:ok, %{"mysql" => mysql("ONLINE", "SECONDARY"), "redis" => redis_replica("down")}}
        )

      assert {:refuse, "redis_replicas_at_risk", _} = S.fence_decision(facts, true, @quorum, 3)
    end

    test "the Redis master with too few replicas" do
      facts =
        Map.put(
          healthy(),
          "server1",
          {:ok, %{"mysql" => mysql("ONLINE", "PRIMARY"), "redis" => redis_master(1)}}
        )

      assert {:refuse, "redis_replicas_at_risk", _} = S.fence_decision(facts, true, @quorum, 3)
    end

    test "two Redis masters" do
      facts =
        Map.put(
          healthy(),
          "server2",
          {:ok, %{"mysql" => mysql("ONLINE", "SECONDARY"), "redis" => redis_master()}}
        )

      assert {:refuse, "redis_master_unclear", _} = S.fence_decision(facts, true, @quorum, 3)
    end

    test "no Sentinel quorum" do
      no_quorum = {:ok, %{"ckquorum_ok" => false, "ckquorum" => "NOQUORUM 1 usable Sentinels"}}

      assert {:refuse, "sentinel_quorum_at_risk", detail} =
               S.fence_decision(healthy(), true, no_quorum, 3)

      assert detail =~ "NOQUORUM"
    end
  end

  describe "guard_rpc/1" do
    test "a remote exit is an error, never a crash of the wave" do
      assert {:error, {:exit, _}} = S.guard_rpc(fn -> exit({:exception, :boom}) end)
    end

    test "a missing module on the host is :no_agent_support" do
      assert {:error, :no_agent_support} =
               S.guard_rpc(fn -> :erlang.error({:exception, :undef, []}) end)
    end

    test "a lost node is an error" do
      assert {:error, {:erpc, :noconnection}} =
               S.guard_rpc(fn -> :erlang.error({:erpc, :noconnection}) end)
    end

    test "an answer passes through" do
      assert {:ok, %{}} = S.guard_rpc(fn -> {:ok, %{}} end)
    end
  end

  describe "mysql_candidate/2" do
    test "the ONLINE secondary with weight, never the voter" do
      assert S.mysql_candidate("server1", healthy()) == {:ok, "server2"}
    end

    test "only the voter left: refused" do
      facts = Map.put(healthy(), "server2", {:error, :not_running})
      assert {:refuse, "no_mysql_candidate", _} = S.mysql_candidate("server1", facts)
    end
  end

  describe "rejoin_decision/2" do
    test "every member ONLINE and Redis whole: done" do
      assert S.rejoin_decision(healthy(), 3) == :ok
    end

    test "the rebooted member still RECOVERING: pending" do
      facts =
        Map.update!(healthy(), "server2", fn {:ok, f} ->
          {:ok, %{f | "mysql" => mysql("ONLINE", "PRIMARY", 50, 2, 3)}}
        end)

      facts =
        Map.update!(facts, "server1", fn {:ok, f} ->
          {:ok, %{f | "mysql" => mysql("RECOVERING", "SECONDARY", 50, 2, 3)}}
        end)

      assert {:pending, detail} = S.rejoin_decision(facts, 3)
      assert detail =~ "MySQL"
    end

    test "the rebooted Redis not yet a connected replica: pending" do
      facts =
        Map.put(
          healthy(),
          "server1",
          {:ok, %{"mysql" => mysql("ONLINE", "SECONDARY"), "redis" => redis_replica("down")}}
        )

      facts =
        Map.put(
          facts,
          "server2",
          {:ok, %{"mysql" => mysql("ONLINE", "PRIMARY"), "redis" => redis_master(1)}}
        )

      assert {:pending, detail} = S.rejoin_decision(facts, 3)
      assert detail =~ "Redis"
    end

    test "no group and no Sentinel: done at once" do
      assert S.rejoin_decision(%{"server1" => {:error, :not_running}}, 3) == :ok
    end
  end

  describe "switch/1 with injected host calls" do
    setup do
      {:ok, store} = Agent.start_link(fn -> %{facts: healthy(), calls: []} end)
      test_pid = self()

      Application.put_env(:ops_center, :sql_redis_switchover,
        facts_fun: fn -> Agent.get(store, & &1.facts) end,
        group_fun: fn -> true end,
        verify_timeout_ms: 500,
        poll_ms: 10,
        call_fun: fn server, action ->
          send(test_pid, {:call, server, action})
          Agent.update(store, &%{&1 | calls: &1.calls ++ [{server, action}]})

          case action do
            :sentinel ->
              @quorum

            :promote_mysql ->
              Agent.update(store, fn st ->
                %{
                  st
                  | facts:
                      st.facts
                      |> put_in_mysql("server1", mysql("ONLINE", "SECONDARY"))
                      |> put_in_mysql(server, mysql("ONLINE", "PRIMARY"))
                }
              end)

              {:ok, %{"result" => "promoted"}}

            :failover_redis ->
              Agent.update(store, fn st ->
                %{
                  st
                  | facts:
                      st.facts
                      |> put_in_redis("server1", redis_replica())
                      |> put_in_redis("server2", redis_master())
                }
              end)

              {:ok, %{"result" => "failover_started"}}
          end
        end
      )

      on_exit(fn -> Application.delete_env(:ops_center, :sql_redis_switchover) end)
      %{store: store}
    end

    test "the primary and master move to server2, verified" do
      assert {:ok, evidence} = S.switch("server1")
      assert evidence =~ "MySQL primary server1 -> server2"
      assert evidence =~ "Redis master"
      assert_received {:call, "server2", :promote_mysql}
      assert_received {:call, other, :failover_redis}
      assert other != "server1"
    end

    test "a host that is neither primary nor master: nothing moves", %{store: store} do
      assert {:ok, _} = S.switch("server3")
      assert store |> Agent.get(& &1.calls) |> Enum.reject(&match?({_, :sentinel}, &1)) == []
    end

    test "a promote that does not take: an error, not a reboot", %{store: store} do
      Application.put_env(
        :ops_center,
        :sql_redis_switchover,
        Keyword.put(Application.get_env(:ops_center, :sql_redis_switchover), :call_fun, fn
          _server, :sentinel -> @quorum
          _server, _ -> {:ok, %{"result" => "promoted"}}
        end)
      )

      assert {:error, "mysql_switch_unverified", _} = S.switch("server1")

      assert Agent.get(store, & &1.facts)["server1"]
             |> elem(1)
             |> get_in(["mysql", "member_role"]) == "PRIMARY"
    end
  end

  defp put_in_mysql(facts, server, m), do: Map.update!(facts, server, fn {:ok, f} -> {:ok, %{f | "mysql" => m}} end)

  defp put_in_redis(facts, server, r), do: Map.update!(facts, server, fn {:ok, f} -> {:ok, %{f | "redis" => r}} end)
end
