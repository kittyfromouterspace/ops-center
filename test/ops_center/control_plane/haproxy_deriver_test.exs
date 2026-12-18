defmodule OpsCenter.ControlPlane.HAProxyDeriverTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.HAProxyDeriver

  describe "mode/0" do
    setup do
      prev = Application.get_env(:ops_center, :haproxy_deriver_mode)
      on_exit(fn -> Application.put_env(:ops_center, :haproxy_deriver_mode, prev) end)
      :ok
    end

    test "defaults to :disabled when unset" do
      Application.delete_env(:ops_center, :haproxy_deriver_mode)
      assert HAProxyDeriver.mode() == :disabled
    end

    test "honours :shadow / :authoritative / :disabled" do
      for mode <- [:shadow, :authoritative, :disabled] do
        Application.put_env(:ops_center, :haproxy_deriver_mode, mode)
        assert HAProxyDeriver.mode() == mode
      end
    end

    test "treats unknown values as :disabled (fail-safe)" do
      Application.put_env(:ops_center, :haproxy_deriver_mode, :nonsense)
      assert HAProxyDeriver.mode() == :disabled
    end
  end

  describe "GenServer lifecycle" do
    test "starts and stops cleanly without subscribing in test mode" do
      {:ok, pid} =
        HAProxyDeriver.start_link(
          name: :"haproxy_deriver_test_#{System.unique_integer([:positive])}",
          subscribe?: false,
          interval_ms: 60_000
        )

      assert Process.alive?(pid)

      # Send a periodic_tick directly; mode is :disabled so it should
      # be a no-op and not crash.
      Application.put_env(:ops_center, :haproxy_deriver_mode, :disabled)
      send(pid, :periodic_tick)
      Process.sleep(50)
      assert Process.alive?(pid)

      GenServer.stop(pid)
    end

    test "ignores unrelated PubSub messages" do
      {:ok, pid} =
        HAProxyDeriver.start_link(
          name: :"haproxy_deriver_test_#{System.unique_integer([:positive])}",
          subscribe?: false,
          interval_ms: 60_000
        )

      send(pid, {:something_else, :whatever})
      send(pid, :random_atom)
      Process.sleep(20)
      assert Process.alive?(pid)

      GenServer.stop(pid)
    end
  end

  describe "projects_with_open_swaps/0 (Part C swap-defer gate)" do
    alias OpsCenter.Domain.SwapAttempt
    alias OpsCenter.Factory

    defp open_swap!(project, server) do
      SwapAttempt
      |> Ash.Changeset.for_create(
        :start,
        %{
          project_id: project.id,
          server_id: server.id,
          target_version: "newhash",
          target_config_hash: "cfg",
          previous_version: "oldhash"
        },
        authorize?: false
      )
      |> Ash.create!()
    end

    test "includes a project with an open swap, excludes one without" do
      server = Factory.create!(:server)
      swapping = Factory.create!(:project)
      idle = Factory.create!(:project)

      open_swap!(swapping, server)

      ids = HAProxyDeriver.projects_with_open_swaps()

      assert MapSet.member?(ids, swapping.id)
      refute MapSet.member?(ids, idle.id)
    end

    test "a swap that has ended no longer defers the project" do
      server = Factory.create!(:server)
      project = Factory.create!(:project)

      attempt = open_swap!(project, server)
      assert MapSet.member?(HAProxyDeriver.projects_with_open_swaps(), project.id)

      attempt
      |> Ash.Changeset.for_update(:end_attempt, %{outcome: :converged}, authorize?: false)
      |> Ash.update!()

      refute MapSet.member?(HAProxyDeriver.projects_with_open_swaps(), project.id)
    end

    # B-473: a swap that never closes (stuck drain / hand-reaped VM) must not
    # freeze routing forever — past the defer window the deriver re-asserts.
    test "a still-open swap older than the defer window no longer defers the project" do
      import Ecto.Query, only: [from: 2]

      server = Factory.create!(:server)
      project = Factory.create!(:project)

      open_swap!(project, server)
      assert MapSet.member?(HAProxyDeriver.projects_with_open_swaps(), project.id)

      # Age the (still un-ended) swap past the Part-C defer window. Only the one
      # swap exists in this sandboxed test, so aging all open swaps is safe.
      stale = DateTime.shift(DateTime.utc_now(), second: -601)

      {n, _} =
        OpsCenter.Repo.update_all(
          from(s in "swap_attempts", where: is_nil(s.ended_at)),
          set: [started_at: stale]
        )

      assert n >= 1
      refute MapSet.member?(HAProxyDeriver.projects_with_open_swaps(), project.id)
    end
  end
end
