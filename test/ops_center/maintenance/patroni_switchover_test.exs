defmodule OpsCenter.Maintenance.PatroniSwitchoverTest do
  @moduledoc "B-3045: the planned Patroni switchover the leader's reboot needs, as coded assertions."
  use ExUnit.Case, async: false

  alias OpsCenter.Maintenance.PatroniSwitchover

  setup do
    prev = Application.get_env(:ops_center, :patroni_switchover)
    on_exit(fn -> Application.put_env(:ops_center, :patroni_switchover, prev || []) end)
    :ok
  end

  defp member(name, attrs \\ %{}) do
    Map.merge(
      %{
        "member" => name,
        "role" => "replica",
        "state" => "streaming",
        "lag" => 0,
        "leader" => false,
        "nofailover" => false
      },
      attrs
    )
  end

  defp leader(name), do: member(name, %{"role" => "leader", "state" => "running", "lag" => nil, "leader" => true})

  # Today's live shape: server4 leads, server5 streams at lag 0, server3 is nofailover.
  defp healthy(leader_name \\ "server4") do
    others = Enum.reject(["server4", "server5"], &(&1 == leader_name))

    {:ok,
     %{
       leader_view: true,
       divergent: false,
       members:
         [leader(leader_name)] ++
           Enum.map(others, &member/1) ++ [member("server3", %{"nofailover" => true})]
     }}
  end

  defp configure(opts) do
    base = [
      password: "secret",
      cluster_fun: fn -> healthy() end,
      slot_fun: fn _ -> {:ok, true} end,
      post_fun: fn _, _ -> :ok end,
      verify_timeout_ms: 50,
      poll_ms: 5
    ]

    Application.put_env(:ops_center, :patroni_switchover, Keyword.merge(base, opts))
  end

  describe "pick_candidate/2" do
    test "the streaming lag-0 replica without nofailover" do
      assert {:ok, "server5"} = PatroniSwitchover.pick_candidate(healthy(), "server4")
    end

    test "never a nofailover member, even when it is the only replica" do
      cluster =
        {:ok,
         %{
           leader_view: true,
           divergent: false,
           members: [leader("server4"), member("server3", %{"nofailover" => true})]
         }}

      assert {:refuse, "no_switchover_candidate", _} =
               PatroniSwitchover.pick_candidate(cluster, "server4")
    end

    test "never a lagging or non-streaming replica" do
      for bad <- [%{"lag" => 12}, %{"state" => "starting"}, %{"lag" => nil}] do
        cluster =
          {:ok,
           %{
             leader_view: true,
             divergent: false,
             members: [leader("server4"), member("server5", bad)]
           }}

        assert {:refuse, "no_switchover_candidate", _} =
                 PatroniSwitchover.pick_candidate(cluster, "server4")
      end
    end

    test "refuses without a majority view, on divergence, or when unreachable" do
      assert {:refuse, "no_majority_view", _} =
               PatroniSwitchover.pick_candidate(
                 {:ok, %{leader_view: false, divergent: false, members: []}},
                 "server4"
               )

      assert {:refuse, "patroni_divergent", _} =
               PatroniSwitchover.pick_candidate(
                 {:ok, %{leader_view: true, divergent: true}},
                 "server4"
               )

      assert {:refuse, "patroni_unreachable", _} =
               PatroniSwitchover.pick_candidate({:error, :unreachable}, "server4")
    end

    test "refuses when the host is not the majority's leader" do
      assert {:refuse, "not_the_leader", _} =
               PatroniSwitchover.pick_candidate(healthy("server5"), "server4")
    end
  end

  describe "preflight/1" do
    test "passes with candidate, active slot and credential" do
      configure([])
      assert {:ok, "server5", evidence} = PatroniSwitchover.preflight("server4")
      assert evidence =~ "server5"
    end

    test "refuses an inactive or missing replication slot" do
      configure(slot_fun: fn _ -> {:ok, false} end)
      assert {:refuse, "replication_slot_inactive", _} = PatroniSwitchover.preflight("server4")

      configure(slot_fun: fn _ -> {:ok, nil} end)
      assert {:refuse, "replication_slot_missing", _} = PatroniSwitchover.preflight("server4")
    end

    test "refuses without the REST credential instead of trying" do
      configure(password: nil)
      assert {:refuse, "no_restapi_credential", _} = PatroniSwitchover.preflight("server4")
    end
  end

  describe "switchover/1" do
    test "posts leader+candidate and verifies the majority now names the candidate" do
      me = self()
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      configure(
        post_fun: fn l, c ->
          send(me, {:posted, l, c})
          :ok
        end,
        # The preflight read sees server4 leading; after the POST, server5 does.
        cluster_fun: fn ->
          n = Agent.get_and_update(calls, &{&1, &1 + 1})
          if n == 0, do: healthy("server4"), else: healthy("server5")
        end
      )

      assert {:ok, evidence} = PatroniSwitchover.switchover("server4")
      assert_received {:posted, "server4", "server5"}
      assert evidence =~ "server4 -> server5"
    end

    test "a move the majority never confirms is an error, not a success" do
      configure([])
      assert {:error, "switchover_not_verified", _} = PatroniSwitchover.switchover("server4")
    end

    test "a refused POST is an error" do
      configure(post_fun: fn _, _ -> {:error, {:http, 412, "candidate not healthy"}} end)
      assert {:error, "switchover_failed", detail} = PatroniSwitchover.switchover("server4")
      assert detail =~ "412"
    end

    test "nothing is posted when the preflight refuses" do
      me = self()

      configure(
        slot_fun: fn _ -> {:ok, false} end,
        post_fun: fn _, _ ->
          send(me, :posted)
          :ok
        end
      )

      assert {:refuse, "replication_slot_inactive", _} = PatroniSwitchover.switchover("server4")
      refute_received :posted
    end
  end

  describe "quorum_fence/1 (B-3047)" do
    test "ok when every OTHER voter is healthy in the majority view" do
      configure(voters_fun: fn -> ["server3", "server4", "server5"] end)
      assert PatroniSwitchover.quorum_fence("server5") == :ok
      assert PatroniSwitchover.quorum_fence("server4") == :ok
    end

    test "refuses while another voter is absent (server3 being rebooted by hand)" do
      configure(
        voters_fun: fn -> ["server3", "server4", "server5"] end,
        cluster_fun: fn ->
          {:ok, %{leader_view: true, divergent: false, members: [leader("server4"), member("server5")]}}
        end
      )

      assert {:refuse, "raft_quorum_at_risk", detail} = PatroniSwitchover.quorum_fence("server5")
      assert detail =~ "server3 (absent from the majority view)"
    end

    test "refuses while another voter is not streaming, or without a majority view" do
      configure(
        voters_fun: fn -> ["server3", "server4", "server5"] end,
        cluster_fun: fn ->
          {:ok,
           %{
             leader_view: true,
             divergent: false,
             members: [
               leader("server4"),
               member("server5"),
               member("server3", %{"state" => "starting", "nofailover" => true})
             ]
           }}
        end
      )

      assert {:refuse, "raft_quorum_at_risk", _} = PatroniSwitchover.quorum_fence("server5")

      # Keep the voters stubbed: without voters_fun the fence reads the servers
      # table, and this test has no sandbox checkout (it then used whichever
      # shared owner an earlier test left, and failed when that owner was gone).
      configure(
        voters_fun: fn -> ["server3", "server4", "server5"] end,
        cluster_fun: fn -> {:ok, %{leader_view: false, divergent: false, members: []}} end
      )

      assert {:refuse, "raft_quorum_at_risk", _} = PatroniSwitchover.quorum_fence("server5")
    end
  end

  describe "rejoined?/1" do
    test "ok once the member is a streaming replica at lag 0" do
      configure(cluster_fun: fn -> healthy("server5") end)
      assert PatroniSwitchover.rejoined?("server4") == :ok
    end

    test "pending while it is missing or catching up" do
      configure(
        cluster_fun: fn ->
          {:ok,
           %{
             leader_view: true,
             divergent: false,
             members: [leader("server5"), member("server4", %{"lag" => 4096})]
           }}
        end
      )

      assert {:pending, _} = PatroniSwitchover.rejoined?("server4")

      configure(
        cluster_fun: fn ->
          {:ok, %{leader_view: true, divergent: false, members: [leader("server5")]}}
        end
      )

      assert {:pending, _} = PatroniSwitchover.rejoined?("server4")
    end
  end
end
